defmodule Sidereon.Coordinates do
  @moduledoc """
  Coordinate frame transformations for satellite state vectors.

  Supports:
  - TEME → GCRS coordinate conversion with committed oracle fixtures
  - GCRS → ITRS (Earth-fixed / ECEF)
  - ITRS → GCRS, and GCRS → TEME
  - The rotations between GCRS, ITRS and the mean and true equator of date, with a
    stated pole and rule for UT1
  - Mean and apparent sidereal time
  - ITRS → Geodetic (WGS84 lat/lon/alt)
  - Geodetic → ITRS
  - Topocentric (azimuth/elevation/range) from a ground station

  UTC datetime inputs resolve time scales internally. The mean-of-date
  rotations use the mean equator and equinox at the supplied instant.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.EOP
  alias Sidereon.EOP.{TimeScales, TimeTables}
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
  alias Sidereon.NIF
  alias Sidereon.UtcDateTime
  alias Sidereon.Validation.{Numbers, OptionKeys, Terms}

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
  @option_keys {[:skyfield_compat], raise: true}
  def teme_to_gcrs(%{position: {x, y, z}, velocity: {vx, vy, vz}}, datetime, opts \\ []) do
    datetime_tuple = UtcDateTime.to_nif_tuple(datetime)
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
  @option_keys {[:skyfield_compat], raise: true}
  def gcrs_to_itrs(%{position: {x, y, z}}, datetime, opts \\ []) do
    datetime_tuple = UtcDateTime.to_nif_tuple(datetime)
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
    datetime_tuple = UtcDateTime.to_nif_tuple(datetime)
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
  @option_keys {[:skyfield_compat], raise: true}
  def to_topocentric(%{position: {x, y, z}}, datetime, station, opts \\ []) do
    datetime_tuple = UtcDateTime.to_nif_tuple(datetime)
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

  @doc "Return the rotation from GCRS to the mean equator and equinox of date."
  @spec gcrs_to_mean_of_date_matrix(datetime()) :: {:ok, [Sidereon.Bodies.vector()]} | {:error, FrameTransformError.t()}
  def gcrs_to_mean_of_date_matrix(datetime),
    do: NIF.gcrs_to_mean_of_date_matrix(UtcDateTime.to_nif_tuple(datetime)) |> decode_celestial()

  @doc "Return the rotation from the mean equator and equinox of date to GCRS."
  @spec mean_of_date_to_gcrs_matrix(datetime()) :: {:ok, [Sidereon.Bodies.vector()]} | {:error, FrameTransformError.t()}
  def mean_of_date_to_gcrs_matrix(datetime),
    do: NIF.mean_of_date_to_gcrs_matrix(UtcDateTime.to_nif_tuple(datetime)) |> decode_celestial()

  @doc """
  Return the 3x3 TEME-to-GCRS rotation matrix `R` at a UTC datetime or
  `%Sidereon.EOP.TimeScales{}`.

  Row-major list of three 3-tuples `[row0, row1, row2]`, matching
  `gcrs_to_mean_of_date_matrix/1`. To rotate a 3x3 TEME position covariance into
  GCRS at a TCA epoch, use `Sidereon.Conjunction.teme_to_gcrs_position_covariance/2`
  or form `R * P_teme * R^T`.
  """
  @spec teme_to_gcrs_matrix(datetime() | NaiveDateTime.t() | TimeScales.t()) ::
          {:ok, [Sidereon.Bodies.vector()]} | {:error, FrameTransformError.t()}
  def teme_to_gcrs_matrix(%TimeScales{} = ts) do
    with {:ok, jd_whole} <-
           Numbers.finite_float(ts.jd_whole, on_error: fn _ -> coord_invalid("jd_whole", "must be finite") end),
         {:ok, ut1_fraction} <-
           Numbers.finite_float(ts.ut1_fraction, on_error: fn _ -> coord_invalid("ut1_fraction", "must be finite") end),
         {:ok, tt_fraction} <-
           Numbers.finite_float(ts.tt_fraction, on_error: fn _ -> coord_invalid("tt_fraction", "must be finite") end),
         {:ok, tdb_fraction} <-
           Numbers.finite_float(ts.tdb_fraction, on_error: fn _ -> coord_invalid("tdb_fraction", "must be finite") end),
         {:ok, jd_ut1} <-
           Numbers.finite_float(ts.jd_ut1, on_error: fn _ -> coord_invalid("jd_ut1", "must be finite") end),
         {:ok, jd_tt} <-
           Numbers.finite_float(ts.jd_tt, on_error: fn _ -> coord_invalid("jd_tt", "must be finite") end),
         {:ok, jd_tdb} <-
           Numbers.finite_float(ts.jd_tdb, on_error: fn _ -> coord_invalid("jd_tdb", "must be finite") end),
         {:ok, degraded} <-
           Terms.member(ts.ut1_degraded, [nil, :before_coverage, :after_coverage], fn _ ->
             coord_invalid("ut1_degraded", "must be nil, :before_coverage, or :after_coverage")
           end) do
      NIF.teme_to_gcrs_matrix_from_time_scales(
        jd_whole,
        ut1_fraction,
        tt_fraction,
        tdb_fraction,
        jd_ut1,
        jd_tt,
        jd_tdb,
        degraded
      )
      |> decode_celestial()
    end
  end

  def teme_to_gcrs_matrix(datetime) do
    with {:ok, dt_tuple} <-
           Terms.utc_datetime_nif_tuple(datetime, fn _ -> coord_invalid("datetime", "invalid UTC datetime") end) do
      NIF.teme_to_gcrs_matrix(dt_tuple) |> decode_celestial()
    end
  end

  @doc "Rotate a 3-vector from GCRS to the mean equator and equinox of date."
  @spec gcrs_to_mean_of_date_vector(vec3(), datetime()) ::
          {:ok, Sidereon.Bodies.vector()} | {:error, FrameTransformError.t()}
  def gcrs_to_mean_of_date_vector({x, y, z}, datetime),
    do:
      NIF.gcrs_to_mean_of_date_vector({x / 1.0, y / 1.0, z / 1.0}, UtcDateTime.to_nif_tuple(datetime))
      |> decode_celestial()

  @doc "Rotate a 3-vector from the mean equator and equinox of date to GCRS."
  @spec mean_of_date_to_gcrs_vector(vec3(), datetime()) ::
          {:ok, Sidereon.Bodies.vector()} | {:error, FrameTransformError.t()}
  def mean_of_date_to_gcrs_vector({x, y, z}, datetime),
    do:
      NIF.mean_of_date_to_gcrs_vector({x / 1.0, y / 1.0, z / 1.0}, UtcDateTime.to_nif_tuple(datetime))
      |> decode_celestial()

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
  def teme_to_gcrs_with_tables(state, datetime, tables, validity \\ CoreDefaults.get(:time_tables, :validity)) do
    with {:ok, {x, y, z}, {vx, vy, vz}} <- validate_state_vectors(state),
         {:ok, dt_tuple} <-
           Terms.utc_datetime_nif_tuple(datetime, fn _ -> coord_invalid("datetime", "invalid UTC datetime") end),
         {:ok, %TimeTables{handle: tables_handle}} <-
           Terms.struct_of(tables, TimeTables, fn _ -> coord_invalid("tables", "expected Sidereon.EOP.TimeTables") end),
         {:ok, validity} <- EOP.validate_validity(validity) do
      case NIF.eop_teme_to_gcrs_with_tables(tables_handle, x, y, z, vx, vy, vz, dt_tuple, validity) do
        {:ok, {pos, vel}} -> {:ok, %{position: pos, velocity: vel}}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc """
  Convert a GCRS position to ITRS using caller-loaded `Sidereon.EOP.TimeTables`.
  """
  @spec gcrs_to_itrs_with_tables(%{position: vec3()}, datetime(), TimeTables.t(), :strict | :permissive) ::
          {:ok, {float(), float(), float()}} | {:error, FrameTransformError.t()}
  def gcrs_to_itrs_with_tables(state, datetime, tables, validity \\ CoreDefaults.get(:time_tables, :validity)) do
    with {:ok, {x, y, z}} <- validate_position_map(state),
         {:ok, dt_tuple} <-
           Terms.utc_datetime_nif_tuple(datetime, fn _ -> coord_invalid("datetime", "invalid UTC datetime") end),
         {:ok, %TimeTables{handle: tables_handle}} <-
           Terms.struct_of(tables, TimeTables, fn _ -> coord_invalid("tables", "expected Sidereon.EOP.TimeTables") end),
         {:ok, validity} <- EOP.validate_validity(validity) do
      case NIF.eop_gcrs_to_itrs_with_tables(tables_handle, x, y, z, dt_tuple, validity) do
        {:ok, pos} -> {:ok, pos}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc """
  Convert an ITRS position to GCRS using caller-loaded `Sidereon.EOP.TimeTables`.
  """
  @spec itrs_to_gcrs_with_tables(vec3(), datetime(), TimeTables.t(), :strict | :permissive) ::
          {:ok, {float(), float(), float()}} | {:error, FrameTransformError.t()}
  def itrs_to_gcrs_with_tables(pos, datetime, tables, validity \\ CoreDefaults.get(:time_tables, :validity)) do
    with {:ok, {x, y, z}} <-
           Numbers.finite_vec3(pos, on_error: fn _ -> coord_invalid("position", "must be a finite 3-tuple") end),
         {:ok, dt_tuple} <-
           Terms.utc_datetime_nif_tuple(datetime, fn _ -> coord_invalid("datetime", "invalid UTC datetime") end),
         {:ok, %TimeTables{handle: tables_handle}} <-
           Terms.struct_of(tables, TimeTables, fn _ -> coord_invalid("tables", "expected Sidereon.EOP.TimeTables") end),
         {:ok, validity} <- EOP.validate_validity(validity) do
      case NIF.eop_itrs_to_gcrs_with_tables(tables_handle, x, y, z, dt_tuple, validity) do
        {:ok, pos} -> {:ok, pos}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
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
        state,
        datetime,
        station,
        tables,
        validity \\ CoreDefaults.get(:time_tables, :validity)
      ) do
    with {:ok, {x, y, z}} <- validate_position_map(state),
         {:ok, dt_tuple} <-
           Terms.utc_datetime_nif_tuple(datetime, fn _ -> coord_invalid("datetime", "invalid UTC datetime") end),
         {:ok, {lat, lon, alt_km}} <- validate_station(station),
         {:ok, %TimeTables{handle: tables_handle}} <-
           Terms.struct_of(tables, TimeTables, fn _ -> coord_invalid("tables", "expected Sidereon.EOP.TimeTables") end),
         {:ok, validity} <- EOP.validate_validity(validity) do
      case NIF.eop_gcrs_to_topocentric_with_tables(tables_handle, x, y, z, lat, lon, alt_km, dt_tuple, validity) do
        {:ok, {az, el, range_km}} ->
          {:ok, %Sidereon.LookAngle{azimuth: az, elevation: el, range_km: range_km}}

        {:error, details} ->
          {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @typedoc """
  The instant of a frame conversion: a `Sidereon.EOP.TimeScales`, or anything
  `Sidereon.GNSS.Time.time_scales_at/2` takes, with the built-in tables.
  """
  @type frame_time :: TimeScales.t() | DateTime.t() | NaiveDateTime.t() | tuple()
  @type frame :: :gcrs | :itrs | :mean_of_date | :true_of_date
  @type side :: :before_coverage | :after_coverage | nil
  @type frame_error :: FrameTransformError.t() | {:invalid_option, atom()} | {:unsupported_option, atom()}

  @doc """
  The rotation from one frame to another at an instant, as three rows.

  The pairs are `:gcrs` and `:itrs`, `:gcrs` and `:mean_of_date`, both in either direction,
  `:mean_of_date` to `:itrs`, and `:gcrs` to `:true_of_date`; any other pair is
  `{:error, {:unsupported_rotation, from, to}}`.

  ## Options

    * `:polar_motion` - `{xp_rad, yp_rad}`; without it the pole is at zero. Only a rotation
      from or to `:itrs` takes it.
    * `:validity` - `:strict` (default) refuses an instant outside the UT1 table with an
      error of kind `:ut1_outside_coverage`, `:permissive` uses the
      long-term UT1 there.

  Returns `{:ok, %{matrix: rows, degraded: side}}`, where `side` is that of the table the
  result departs from, or `nil`.
  """
  @spec rotation_matrix(frame(), frame(), frame_time(), keyword()) ::
          {:ok, %{matrix: [Sidereon.Bodies.vector()], degraded: side()}}
          | {:error, frame_error() | {:unsupported_rotation, term(), term()}}
  @option_keys [:polar_motion, :validity]
  def rotation_matrix(from, to, time, opts \\ [])

  def rotation_matrix(from, to, time, opts) when is_atom(from) and is_atom(to) do
    with :ok <- if(:itrs in [from, to], do: :ok, else: OptionKeys.idle(opts, [:polar_motion], :unsupported_option)),
         {:ok, scales, pole, validity} <- frame_inputs(time, opts) do
      case NIF.frame_rotation(scales, from, to, pole, validity) do
        {:error, {:unsupported_rotation, _, _}} = error -> error
        result -> with_side(result, &%{matrix: &1})
      end
    end
  end

  def rotation_matrix(from, to, _time, _opts), do: {:error, {:unsupported_rotation, from, to}}

  @doc """
  Convert a position in kilometres from `:gcrs` to `:itrs` or back.

  Takes the options of `rotation_matrix/4`, and `:skyfield_compat` (default `false`) for the
  direction to `:itrs`, see `gcrs_to_itrs/3`.

  Returns `{:ok, %{position_km: position, degraded: side}}`.
  """
  @spec convert_position(vec3(), :gcrs | :itrs, :gcrs | :itrs, frame_time(), keyword()) ::
          {:ok, %{position_km: Sidereon.Bodies.vector(), degraded: side()}}
          | {:error, frame_error() | {:unsupported_rotation, term(), term()}}
  @option_keys [:polar_motion, :skyfield_compat, :validity]
  def convert_position(position_km, from, to, time, opts \\ [])

  def convert_position(position_km, from, to, time, opts) when {from, to} in [{:gcrs, :itrs}, {:itrs, :gcrs}] do
    with :ok <- if(to == :itrs, do: :ok, else: OptionKeys.idle(opts, [:skyfield_compat], :unsupported_option)),
         {:ok, compat} <- compat_option(opts),
         {:ok, position} <- vector(position_km, "position_km"),
         {:ok, scales, pole, validity} <- frame_inputs(time, opts) do
      NIF.frame_position(scales, to == :itrs, position, pole, compat, validity)
      |> with_side(&%{position_km: &1})
    end
  end

  def convert_position(_position_km, from, to, _time, _opts), do: {:error, {:unsupported_rotation, from, to}}

  @doc """
  Convert a GCRS state to TEME, the inverse of `teme_to_gcrs/3`.

  Options are `:skyfield_compat` (default `false`) and `:validity`, see `rotation_matrix/4`.
  Returns `{:ok, %{position: km, velocity: km_s, degraded: side}}`.
  """
  @spec gcrs_to_teme(state(), frame_time(), keyword()) ::
          {:ok, %{position: Sidereon.Bodies.vector(), velocity: Sidereon.Bodies.vector(), degraded: side()}}
          | {:error, frame_error()}
  @option_keys [:skyfield_compat, :validity]
  def gcrs_to_teme(state, time, opts \\ []) do
    with {:ok, position, velocity} <- validate_state_vectors(state),
         {:ok, compat} <- compat_option(opts),
         {:ok, scales, _pole, validity} <- frame_inputs(time, opts) do
      NIF.gcrs_to_teme(scales, position, velocity, compat, validity)
      |> with_side(fn {position, velocity} -> %{position: position, velocity: velocity} end)
    end
  end

  @doc """
  Mean and apparent sidereal time at Greenwich, in radians.

  The option is `:validity`, see `rotation_matrix/4`. Returns
  `{:ok, %{mean_rad: angle, apparent_rad: angle, degraded: side}}`.
  """
  @spec sidereal_time(frame_time(), keyword()) ::
          {:ok, %{mean_rad: float(), apparent_rad: float(), degraded: side()}} | {:error, frame_error()}
  @option_keys [:validity]
  def sidereal_time(time, opts \\ []) do
    with {:ok, scales, _pole, validity} <- frame_inputs(time, opts) do
      NIF.greenwich_sidereal_time(scales, validity)
      |> with_side(fn {mean, apparent} -> %{mean_rad: mean, apparent_rad: apparent} end)
    end
  end

  @doc "Mean sidereal time at Greenwich in radians, from seconds since J2000 that count as UT1."
  @spec mean_sidereal_time_at_j2000_seconds(number()) :: {:ok, float()} | {:error, FrameTransformError.t()}
  def mean_sidereal_time_at_j2000_seconds(seconds) do
    with {:ok, seconds} <-
           Numbers.finite_float(seconds, on_error: fn _ -> coord_invalid("seconds", "must be finite") end),
         do: NIF.greenwich_mean_sidereal_time_from_j2000_seconds(seconds) |> decode_celestial()
  end

  @doc """
  Azimuth, elevation and range from a WGS84 station to an ITRS position in kilometres.
  """
  @spec itrs_to_topocentric(vec3(), geodetic_input()) ::
          {:ok, Sidereon.LookAngle.t()} | {:error, FrameTransformError.t()}
  def itrs_to_topocentric(target_km, station) do
    with {:ok, target} <- vector(target_km, "target_km"),
         {:ok, station} <- vector(geodetic_parts(station), "station"),
         {:ok, {azimuth, elevation, range_km}} <- decode_celestial(NIF.itrs_to_topocentric(target, station)),
         do: {:ok, %Sidereon.LookAngle{azimuth: azimuth, elevation: elevation, range_km: range_km}}
  end

  # The scales are read without a rule for UT1, which the conversion then applies where it uses UT1.
  @doc false
  def frame_inputs(time, opts) do
    with {:ok, validity} <- EOP.validity_option(opts),
         {:ok, pole} <- pole_option(opts),
         {:ok, scales} <- frame_scales(time),
         do: {:ok, scales, pole, validity}
  end

  defp frame_scales(%TimeScales{} = scales) do
    numbers = Map.take(scales, [:jd_whole, :ut1_fraction, :tt_fraction, :tdb_fraction, :jd_ut1, :jd_tt, :jd_tdb])

    with {:ok, numbers} <-
           Enum.reduce_while(numbers, {:ok, scales}, fn {key, value}, {:ok, scales} ->
             case Numbers.finite_float(value,
                    on_error: fn _ -> coord_invalid(Atom.to_string(key), "must be finite") end
                  ) do
               {:ok, value} -> {:cont, {:ok, Map.put(scales, key, value)}}
               error -> {:halt, error}
             end
           end),
         {:ok, _side} <-
           Terms.member(scales.ut1_degraded, [nil, :before_coverage, :after_coverage], fn _ ->
             coord_invalid("ut1_degraded", "must be nil, :before_coverage, or :after_coverage")
           end),
         do: {:ok, numbers}
  end

  defp frame_scales(time) do
    with {:ok, %{time_scales: scales}} <- Sidereon.GNSS.Time.time_scales_at(time, validity: :permissive),
         do: {:ok, scales}
  end

  defp pole_option(opts) do
    case Keyword.get(opts, :polar_motion) do
      nil -> {:ok, nil}
      pole -> Numbers.finite_pair(pole, on_error: fn _ -> {:invalid_option, :polar_motion} end)
    end
  end

  defp compat_option(opts),
    do: Terms.boolean(Keyword.get(opts, :skyfield_compat, false), fn _ -> {:invalid_option, :skyfield_compat} end)

  defp vector(value, field),
    do: Numbers.finite_vec3(value, on_error: fn _ -> coord_invalid(field, "must be a finite 3-tuple") end)

  defp with_side({:ok, {value, side}}, fields), do: {:ok, Map.put(fields.(value), :degraded, side)}
  defp with_side({:error, details}, _fields), do: {:error, struct!(FrameTransformError, details)}

  defp validate_state_vectors(%{position: pos, velocity: vel}) do
    with {:ok, p} <-
           Numbers.finite_vec3(pos, on_error: fn _ -> coord_invalid("position", "must be a finite 3-tuple") end),
         {:ok, v} <-
           Numbers.finite_vec3(vel, on_error: fn _ -> coord_invalid("velocity", "must be a finite 3-tuple") end) do
      {:ok, p, v}
    end
  end

  defp validate_state_vectors(_other),
    do: {:error, coord_invalid("state", "expected %{position: vec3, velocity: vec3}")}

  defp validate_position_map(%{position: pos}) do
    Numbers.finite_vec3(pos, on_error: fn _ -> coord_invalid("position", "must be a finite 3-tuple") end)
  end

  defp validate_position_map(_other), do: {:error, coord_invalid("state", "expected %{position: vec3}")}

  defp validate_station(%{latitude: lat, longitude: lon, altitude_m: alt_m}) do
    with {:ok, lat_f} <- Numbers.finite_float(lat, on_error: fn _ -> coord_invalid("latitude", "must be finite") end),
         {:ok, lon_f} <- Numbers.finite_float(lon, on_error: fn _ -> coord_invalid("longitude", "must be finite") end),
         {:ok, alt_f} <-
           Numbers.finite_float(alt_m, on_error: fn _ -> coord_invalid("altitude_m", "must be finite") end) do
      {:ok, {lat_f, lon_f, alt_f / 1000.0}}
    end
  end

  defp validate_station(_other),
    do: {:error, coord_invalid("station", "expected %{latitude: _, longitude: _, altitude_m: _}")}

  defp coord_invalid(field, reason) do
    %FrameTransformError{
      kind: :invalid_input,
      detail: %{field: field, reason: reason},
      message: "invalid coordinate input #{field}: #{reason}"
    }
  end

  defp geodetic_parts(%Sidereon.Geodetic{latitude: lat, longitude: lon, altitude_km: alt_km}), do: {lat, lon, alt_km}
  defp geodetic_parts(%{latitude: lat, longitude: lon, altitude_km: alt_km}), do: {lat, lon, alt_km}
  defp geodetic_parts({lat, lon, alt_km}), do: {lat, lon, alt_km}

  defp decode_celestial({:ok, _} = result), do: result
  defp decode_celestial({:error, fields}), do: {:error, struct!(FrameTransformError, fields)}
end

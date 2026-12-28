defmodule Sidereon.Bodies do
  @moduledoc """
  Ground-observer Sun and Moon geometry.

  From a ground station and a UTC instant, answer the "observe the sky from a
  site" questions: the topocentric azimuth/elevation/range of the Sun or Moon,
  the Moon's illuminated fraction, the rise and set of the Sun and the Moon and the
  meridian transits of the Moon over a window. The azimuth/elevation convention matches the satellite
  look-angle path; the Moon vector is geocentric, so the station-to-target
  reduction applies the diurnal parallax that matters for the nearby Moon.

  Precision follows the underlying analytic Sun/Moon series (sub-degree
  positions); this is a planning/visualization lens, not an almanac-grade
  reduction. The ephemeris, topocentric reduction, phase-angle geometry, and
  event refinement all live in the `sidereon-core` Rust core.

  A `station` is `{latitude_deg, longitude_deg, altitude_km}` or a map with
  `:latitude_deg`, `:longitude_deg`, `:altitude_km`. A time is a `DateTime`, a
  `NaiveDateTime` (interpreted as UTC), or a `{{y, m, d}, {h, min, s, us}}`
  tuple.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.Coordinates
  alias Sidereon.CoreDefaults
  alias Sidereon.EOP
  alias Sidereon.Ephemeris
  alias Sidereon.NIF
  alias Sidereon.UtcDateTime
  alias Sidereon.Validation.Numbers

  @type station ::
          {number(), number(), number()}
          | %{latitude_deg: number(), longitude_deg: number(), altitude_km: number()}

  @type time :: DateTime.t() | NaiveDateTime.t() | {tuple(), tuple()}

  @typedoc "Topocentric look angle of a body from a site."
  @type az_el :: %{azimuth_deg: float(), elevation_deg: float(), range_km: float(), degraded: side()}

  @typedoc "The side of the UT1 table a result departs from, or `nil`."
  @type side :: :before_coverage | :after_coverage | nil

  @typedoc "An instant outside the UT1 table under `:strict`."
  @type ut1_error :: {:ut1_outside_coverage, :before_coverage | :after_coverage}

  @typedoc "A rise/set or meridian-transit event."
  @type event :: %{time: DateTime.t(), kind: atom(), elevation_deg: float()}

  @doc """
  Topocentric azimuth/elevation/range of the Sun from a site.

  The option is `:validity`: `:strict` (default) refuses an instant outside the UT1 table,
  `:permissive` uses the long-term UT1 there and names the side in `:degraded`.
  """
  @spec sun_az_el(station(), time(), keyword()) ::
          {:ok, az_el()} | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()} | ut1_error()}
  @option_keys [:validity]
  def sun_az_el(station, time, opts \\ []) do
    with {:ok, station} <- station_parts(station),
         {:ok, validity} <- EOP.validity_option(opts),
         {:ok, {{azimuth_deg, elevation_deg, range_km}, side}} <-
           NIF.bodies_az_el(:sun, station, UtcDateTime.to_nif_tuple(time), validity) do
      {:ok, %{azimuth_deg: azimuth_deg, elevation_deg: elevation_deg, range_km: range_km, degraded: side}}
    end
  end

  @doc """
  Topocentric azimuth/elevation/range of the Moon from a site.

  The option is `:validity`: `:strict` (default) refuses an instant outside the UT1 table,
  `:permissive` uses the long-term UT1 there and names the side in `:degraded`.
  """
  @spec moon_az_el(station(), time(), keyword()) ::
          {:ok, az_el()} | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()} | ut1_error()}
  @option_keys [:validity]
  def moon_az_el(station, time, opts \\ []) do
    with {:ok, station} <- station_parts(station),
         {:ok, validity} <- EOP.validity_option(opts),
         {:ok, {{azimuth_deg, elevation_deg, range_km}, side}} <-
           NIF.bodies_az_el(:moon, station, UtcDateTime.to_nif_tuple(time), validity) do
      {:ok, %{azimuth_deg: azimuth_deg, elevation_deg: elevation_deg, range_km: range_km, degraded: side}}
    end
  end

  @doc """
  Illuminated fraction of the Moon as seen from a site.

  Returns `{:ok, %{illuminated_fraction: k, phase_angle_deg: a, degraded: side}}` with `k` in
  `[0, 1]` (0 = new, 1 = full) and the Sun-Moon-observer phase angle in degrees. The option
  is `:validity`, see `sun_az_el/3`.
  """
  @spec moon_illumination(station(), time(), keyword()) ::
          {:ok, %{illuminated_fraction: float(), phase_angle_deg: float(), degraded: side()}}
          | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()} | ut1_error()}
  @option_keys [:validity]
  def moon_illumination(station, time, opts \\ []) do
    with {:ok, station} <- station_parts(station),
         {:ok, validity} <- EOP.validity_option(opts),
         {:ok, {{fraction, phase_angle_deg}, side}} <-
           NIF.bodies_moon_illumination(station, UtcDateTime.to_nif_tuple(time), validity) do
      {:ok, %{illuminated_fraction: fraction, phase_angle_deg: phase_angle_deg, degraded: side}}
    end
  end

  @doc """
  Topocentric geometric Sun (disk-center) elevation at a site, degrees.

  An instant outside the UT1 table is refused; see `sun_elevation_deg_with_validity/3`.
  """
  @spec sun_elevation_deg(station(), time()) ::
          {:ok, float()} | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()} | ut1_error()}
  def sun_elevation_deg(station, time) do
    with {:ok, %{elevation_deg: elevation_deg}} <- sun_elevation_deg_with_validity(station, time),
         do: {:ok, elevation_deg}
  end

  @doc "`sun_elevation_deg/2` with the option `:validity` of `sun_az_el/3`."
  @spec sun_elevation_deg_with_validity(station(), time(), keyword()) ::
          {:ok, %{elevation_deg: float(), degraded: side()}}
          | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()} | ut1_error()}
  @option_keys [:validity]
  def sun_elevation_deg_with_validity(station, time, opts \\ []) do
    with {:ok, station} <- station_parts(station),
         {:ok, validity} <- EOP.validity_option(opts),
         {:ok, {elevation_deg, side}} <-
           NIF.bodies_elevation_deg(:sun, station, UtcDateTime.to_nif_tuple(time), validity),
         do: {:ok, %{elevation_deg: elevation_deg, degraded: side}}
  end

  @doc """
  Topocentric geometric Moon (disk-center) elevation at a site, degrees.

  An instant outside the UT1 table is refused; see `moon_elevation_deg_with_validity/3`.
  """
  @spec moon_elevation_deg(station(), time()) ::
          {:ok, float()} | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()} | ut1_error()}
  def moon_elevation_deg(station, time) do
    with {:ok, %{elevation_deg: elevation_deg}} <- moon_elevation_deg_with_validity(station, time),
         do: {:ok, elevation_deg}
  end

  @doc "`moon_elevation_deg/2` with the option `:validity` of `sun_az_el/3`."
  @spec moon_elevation_deg_with_validity(station(), time(), keyword()) ::
          {:ok, %{elevation_deg: float(), degraded: side()}}
          | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()} | ut1_error()}
  @option_keys [:validity]
  def moon_elevation_deg_with_validity(station, time, opts \\ []) do
    with {:ok, station} <- station_parts(station),
         {:ok, validity} <- EOP.validity_option(opts),
         {:ok, {elevation_deg, side}} <-
           NIF.bodies_elevation_deg(:moon, station, UtcDateTime.to_nif_tuple(time), validity),
         do: {:ok, %{elevation_deg: elevation_deg, degraded: side}}
  end

  @doc """
  Sun elevation-threshold crossings (sunrise / sunset) over a UTC window.

  ## Options

    * `:elevation_threshold_deg` - crossing threshold (default `-0.833`, the
      standard upper-limb-on-the-horizon convention).
    * `:step_seconds` - event-finder scan step (default `300.0`).
    * `:time_tolerance_seconds` - crossing-time refinement tolerance (default
      `1.0`).

  A window that reaches beyond the UT1 table is refused; see
  `find_sun_elevation_crossings_with_validity/4`.

  Returns `{:ok, [%{time: DateTime, kind: :rising | :setting, elevation_deg:}]}`.
  """
  @spec find_sun_elevation_crossings(station(), time(), time(), keyword()) ::
          {:ok, [event()]} | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()} | ut1_error()}
  @option_keys [:elevation_threshold_deg, :step_seconds, :time_tolerance_seconds]
  def find_sun_elevation_crossings(station, start_time, end_time, opts \\ []),
    do: events(find_sun_elevation_crossings_with_validity(station, start_time, end_time, opts))

  @doc """
  `find_sun_elevation_crossings/4` with the option `:validity` of `sun_az_el/3` in addition.
  Returns `{:ok, %{events: events, degraded: side}}`.
  """
  @spec find_sun_elevation_crossings_with_validity(station(), time(), time(), keyword()) ::
          {:ok, %{events: [event()], degraded: side()}}
          | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()} | ut1_error()}
  @option_keys [:elevation_threshold_deg, :step_seconds, :time_tolerance_seconds, :validity]
  def find_sun_elevation_crossings_with_validity(station, start_time, end_time, opts \\ []) do
    with {:ok, station} <- station_parts(station),
         {:ok, threshold} <- event_option(opts, :elevation_threshold_deg),
         {:ok, step} <- event_option(opts, :step_seconds),
         {:ok, tolerance} <- event_option(opts, :time_tolerance_seconds),
         {:ok, validity} <- EOP.validity_option(opts) do
      NIF.bodies_find_elevation_crossings(
        :sun,
        station,
        UtcDateTime.to_nif_tuple(start_time),
        UtcDateTime.to_nif_tuple(end_time),
        threshold,
        step,
        tolerance,
        validity
      )
      |> decode_events()
    end
  end

  @doc """
  Moon elevation-threshold crossings (moonrise / moonset) over a UTC window.

  ## Options

    * `:elevation_threshold_deg` - crossing threshold (default `-0.833`, the
      standard upper-limb-on-the-horizon convention).
    * `:step_seconds` - event-finder scan step (default `300.0`).
    * `:time_tolerance_seconds` - crossing-time refinement tolerance (default
      `1.0`).

  A window that reaches beyond the UT1 table is refused; see
  `find_moon_elevation_crossings_with_validity/4`.

  Returns `{:ok, [%{time: DateTime, kind: :rising | :setting, elevation_deg:}]}`.
  """
  @spec find_moon_elevation_crossings(station(), time(), time(), keyword()) ::
          {:ok, [event()]} | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()} | ut1_error()}
  @option_keys [:elevation_threshold_deg, :step_seconds, :time_tolerance_seconds]
  def find_moon_elevation_crossings(station, start_time, end_time, opts \\ []),
    do: events(find_moon_elevation_crossings_with_validity(station, start_time, end_time, opts))

  @doc """
  `find_moon_elevation_crossings/4` with the option `:validity` of `sun_az_el/3` in addition.
  Returns `{:ok, %{events: events, degraded: side}}`.
  """
  @spec find_moon_elevation_crossings_with_validity(station(), time(), time(), keyword()) ::
          {:ok, %{events: [event()], degraded: side()}}
          | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()} | ut1_error()}
  @option_keys [:elevation_threshold_deg, :step_seconds, :time_tolerance_seconds, :validity]
  def find_moon_elevation_crossings_with_validity(station, start_time, end_time, opts \\ []) do
    with {:ok, station} <- station_parts(station),
         {:ok, threshold} <- event_option(opts, :elevation_threshold_deg),
         {:ok, step} <- event_option(opts, :step_seconds),
         {:ok, tolerance} <- event_option(opts, :time_tolerance_seconds),
         {:ok, validity} <- EOP.validity_option(opts) do
      NIF.bodies_find_elevation_crossings(
        :moon,
        station,
        UtcDateTime.to_nif_tuple(start_time),
        UtcDateTime.to_nif_tuple(end_time),
        threshold,
        step,
        tolerance,
        validity
      )
      |> decode_events()
    end
  end

  @doc """
  Moon meridian transits (upper and lower culminations) over a UTC window.

  ## Options

    * `:step_seconds` - event-finder scan step (default `300.0`).
    * `:time_tolerance_seconds` - crossing-time refinement tolerance (default
      `1.0`).

  A window that reaches beyond the UT1 table is refused; see
  `find_moon_transits_with_validity/4`.

  Returns `{:ok, [%{time: DateTime, kind: :upper | :lower, elevation_deg:}]}`.
  """
  @spec find_moon_transits(station(), time(), time(), keyword()) ::
          {:ok, [event()]} | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()} | ut1_error()}
  @option_keys [:step_seconds, :time_tolerance_seconds]
  def find_moon_transits(station, start_time, end_time, opts \\ []),
    do: events(find_moon_transits_with_validity(station, start_time, end_time, opts))

  @doc """
  `find_moon_transits/4` with the option `:validity` of `sun_az_el/3` in addition. Returns
  `{:ok, %{events: events, degraded: side}}`.
  """
  @spec find_moon_transits_with_validity(station(), time(), time(), keyword()) ::
          {:ok, %{events: [event()], degraded: side()}}
          | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()} | ut1_error()}
  @option_keys [:step_seconds, :time_tolerance_seconds, :validity]
  def find_moon_transits_with_validity(station, start_time, end_time, opts \\ []) do
    with {:ok, station} <- station_parts(station),
         {:ok, step} <- event_option(opts, :step_seconds),
         {:ok, tolerance} <- event_option(opts, :time_tolerance_seconds),
         {:ok, validity} <- EOP.validity_option(opts) do
      NIF.bodies_find_moon_transits(
        station,
        UtcDateTime.to_nif_tuple(start_time),
        UtcDateTime.to_nif_tuple(end_time),
        step,
        tolerance,
        validity
      )
      |> decode_events()
    end
  end

  @typedoc "The kernel to take the bodies from, or `:analytic` for the built-in series of the Sun and the Moon."
  @type source :: :analytic | Ephemeris.t()

  @doc """
  Apparent geocentric position of a body in kilometres, on the true equator and equinox of
  date.

  `body` is `:sun`, `:moon` or another body of `Sidereon.Ephemeris`, or its NAIF number.
  `time` is what `Sidereon.Coordinates.rotation_matrix/4` takes, and `:validity` its option.
  Returns `{:ok, %{position_km: position, degraded: side}}`.
  """
  @spec apparent_geocentric(source(), atom() | integer(), Coordinates.frame_time(), keyword()) ::
          {:ok, %{position_km: vector(), degraded: side()}} | {:error, term()}
  @option_keys [:validity]
  def apparent_geocentric(source, body, time, opts \\ []) do
    with {:ok, kernel} <- kernel(source),
         {:ok, code} <- Ephemeris.body_code(body),
         {:ok, scales, _pole, validity} <- Coordinates.frame_inputs(time, opts),
         {:ok, {position, side}} <- NIF.body_apparent_geocentric(kernel, scales, code, validity),
         do: {:ok, %{position_km: position, degraded: side}}
  end

  @doc """
  Apparent place of a body seen from a station: right ascension and declination on the true
  equator and equinox of date, hour angle and altitude without refraction, in degrees, and the
  distance in kilometres.

  The arguments are those of `apparent_geocentric/4`.
  """
  @spec apparent_topocentric(source(), atom() | integer(), station(), Coordinates.frame_time(), keyword()) ::
          {:ok,
           %{
             right_ascension_deg: float(),
             declination_deg: float(),
             distance_km: float(),
             hour_angle_deg: float(),
             altitude_deg: float(),
             degraded: side()
           }}
          | {:error, term()}
  @option_keys [:validity]
  def apparent_topocentric(source, body, station, time, opts \\ []) do
    with {:ok, kernel} <- kernel(source),
         {:ok, code} <- Ephemeris.body_code(body),
         {:ok, station} <- station_parts(station),
         {:ok, scales, _pole, validity} <- Coordinates.frame_inputs(time, opts),
         {:ok, {{{right_ascension, declination, distance}, hour_angle, altitude}, side}} <-
           NIF.body_apparent_topocentric(kernel, scales, code, station, validity) do
      {:ok,
       %{
         right_ascension_deg: right_ascension,
         declination_deg: declination,
         distance_km: distance,
         hour_angle_deg: hour_angle,
         altitude_deg: altitude,
         degraded: side
       }}
    end
  end

  defp kernel(:analytic), do: {:ok, nil}
  defp kernel(%Ephemeris{handle: handle}), do: {:ok, handle}
  defp kernel(_other), do: {:error, :invalid_source}

  # --- marshalling ----------------------------------------------------------

  defp station_parts({_lat, _lon, _alt} = station),
    do: Numbers.finite_vec3(station, on_error: fn _ -> {:invalid_input, :station} end)

  defp station_parts(%{latitude_deg: lat, longitude_deg: lon, altitude_km: alt}), do: station_parts({lat, lon, alt})

  defp event_option(opts, key) do
    Numbers.finite_float(Keyword.get(opts, key, CoreDefaults.get(:moon_events, key)),
      on_error: fn _ -> {:invalid_option, key} end
    )
  end

  defp decode_events({:ok, {rows, side}}) do
    events =
      Enum.map(rows, fn {unix_us, kind, elevation_deg} ->
        %{time: DateTime.from_unix!(unix_us, :microsecond), kind: kind, elevation_deg: elevation_deg}
      end)

    {:ok, %{events: events, degraded: side}}
  end

  defp decode_events({:error, _reason} = err), do: err

  defp events({:ok, %{events: events}}), do: {:ok, events}
  defp events(error), do: error

  defmodule SunMoonError do
    @moduledoc "A Sun or Moon ephemeris refusal with input or frame details."
    defstruct [:kind, :detail, :message]
    @type t :: %__MODULE__{kind: atom(), detail: map(), message: String.t()}

    defimpl String.Chars do
      def to_string(error), do: error.message
    end
  end

  @doc "Return geocentric GCRS Sun and Moon positions in metres from Julian centuries of TT."
  @spec sun_moon_gcrs(number()) :: {:ok, {vector(), vector()}} | {:error, SunMoonError.t()}
  def sun_moon_gcrs(epoch) do
    with {:ok, epoch} <- celestial_epoch(epoch), do: NIF.bodies_sun_moon_gcrs(epoch) |> decode_celestial()
  end

  @doc "Return geocentric GCRS Sun and Moon positions in metres at a UTC instant."
  @spec sun_moon_gcrs_at(time()) :: {:ok, {vector(), vector()}} | {:error, SunMoonError.t()}
  def sun_moon_gcrs_at(time), do: NIF.bodies_sun_moon_gcrs_at(UtcDateTime.to_nif_tuple(time)) |> decode_celestial()

  @doc "Return geocentric GCRS Sun and Moon positions in metres at TDB seconds past J2000."
  @spec sun_moon_gcrs_at_tdb_seconds(number()) :: {:ok, {vector(), vector()}} | {:error, SunMoonError.t()}
  def sun_moon_gcrs_at_tdb_seconds(epoch) do
    with {:ok, epoch} <- celestial_epoch(epoch),
         do: NIF.bodies_sun_moon_gcrs_at_tdb_seconds(epoch) |> decode_celestial()
  end

  @typedoc "Cartesian components in metres."
  @type vector :: {float(), float(), float()}
  defp celestial_epoch(epoch) do
    Numbers.finite_float(epoch,
      on_error: fn _ ->
        %SunMoonError{kind: :invalid_input, detail: %{field: :epoch}, message: "epoch is not a finite number"}
      end
    )
  end

  defp decode_celestial({:ok, _} = result), do: result
  defp decode_celestial({:error, fields}), do: {:error, struct!(SunMoonError, fields)}
end

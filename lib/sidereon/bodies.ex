defmodule Sidereon.Bodies do
  @moduledoc """
  Ground-observer Sun and Moon geometry.

  From a ground station and a UTC instant, answer the "observe the sky from a
  site" questions: the topocentric azimuth/elevation/range of the Sun or Moon,
  the Moon's illuminated fraction, and the Moon's rise/set and meridian-transit
  events over a window. The azimuth/elevation convention matches the satellite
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

  alias Sidereon.CoreDefaults
  alias Sidereon.NIF
  alias Sidereon.UtcDateTime
  alias Sidereon.Validation.Numbers

  @type station ::
          {number(), number(), number()}
          | %{latitude_deg: number(), longitude_deg: number(), altitude_km: number()}

  @type time :: DateTime.t() | NaiveDateTime.t() | {tuple(), tuple()}

  @typedoc "Topocentric look angle of a body from a site."
  @type az_el :: %{azimuth_deg: float(), elevation_deg: float(), range_km: float()}

  @typedoc "A Moon rise/set or meridian-transit event."
  @type event :: %{time: DateTime.t(), kind: atom(), elevation_deg: float()}

  @doc """
  Topocentric azimuth/elevation/range of the Sun from a site.
  """
  @spec sun_az_el(station(), time()) :: {:ok, az_el()} | {:error, atom() | {:invalid_input, :station}}
  def sun_az_el(station, time) do
    with {:ok, {lat, lon, alt}} <- station_parts(station) do
      NIF.bodies_sun_az_el(lat, lon, alt, UtcDateTime.to_nif_tuple(time)) |> decode_az_el()
    end
  end

  @doc """
  Topocentric azimuth/elevation/range of the Moon from a site.
  """
  @spec moon_az_el(station(), time()) :: {:ok, az_el()} | {:error, atom() | {:invalid_input, :station}}
  def moon_az_el(station, time) do
    with {:ok, {lat, lon, alt}} <- station_parts(station) do
      NIF.bodies_moon_az_el(lat, lon, alt, UtcDateTime.to_nif_tuple(time)) |> decode_az_el()
    end
  end

  @doc """
  Illuminated fraction of the Moon as seen from a site.

  Returns `{:ok, %{illuminated_fraction: k, phase_angle_deg: a}}` with `k` in
  `[0, 1]` (0 = new, 1 = full) and the Sun-Moon-observer phase angle in degrees.
  """
  @spec moon_illumination(station(), time()) ::
          {:ok, %{illuminated_fraction: float(), phase_angle_deg: float()}}
          | {:error, atom() | {:invalid_input, :station}}
  def moon_illumination(station, time) do
    with {:ok, {lat, lon, alt}} <- station_parts(station),
         {:ok, {fraction, phase_angle_deg}} <-
           NIF.bodies_moon_illumination(lat, lon, alt, UtcDateTime.to_nif_tuple(time)) do
      {:ok, %{illuminated_fraction: fraction, phase_angle_deg: phase_angle_deg}}
    end
  end

  @doc """
  Topocentric geometric Moon (disk-center) elevation at a site, degrees.
  """
  @spec moon_elevation_deg(station(), time()) :: {:ok, float()} | {:error, atom() | {:invalid_input, :station}}
  def moon_elevation_deg(station, time) do
    with {:ok, {lat, lon, alt}} <- station_parts(station) do
      NIF.bodies_moon_elevation_deg(lat, lon, alt, UtcDateTime.to_nif_tuple(time))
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

  Returns `{:ok, [%{time: DateTime, kind: :rising | :setting, elevation_deg:}]}`.
  """
  @spec find_moon_elevation_crossings(station(), time(), time(), keyword()) ::
          {:ok, [event()]} | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()}}
  @option_keys [:elevation_threshold_deg, :step_seconds, :time_tolerance_seconds]
  def find_moon_elevation_crossings(station, start_time, end_time, opts \\ []) do
    with {:ok, {lat, lon, alt}} <- station_parts(station),
         {:ok, threshold} <- event_option(opts, :elevation_threshold_deg),
         {:ok, step} <- event_option(opts, :step_seconds),
         {:ok, tolerance} <- event_option(opts, :time_tolerance_seconds) do
      NIF.bodies_find_moon_elevation_crossings(
        lat,
        lon,
        alt,
        UtcDateTime.to_nif_tuple(start_time),
        UtcDateTime.to_nif_tuple(end_time),
        threshold,
        step,
        tolerance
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

  Returns `{:ok, [%{time: DateTime, kind: :upper | :lower, elevation_deg:}]}`.
  """
  @spec find_moon_transits(station(), time(), time(), keyword()) ::
          {:ok, [event()]} | {:error, atom() | {:invalid_input, :station} | {:invalid_option, atom()}}
  @option_keys [:step_seconds, :time_tolerance_seconds]
  def find_moon_transits(station, start_time, end_time, opts \\ []) do
    with {:ok, {lat, lon, alt}} <- station_parts(station),
         {:ok, step} <- event_option(opts, :step_seconds),
         {:ok, tolerance} <- event_option(opts, :time_tolerance_seconds) do
      NIF.bodies_find_moon_transits(
        lat,
        lon,
        alt,
        UtcDateTime.to_nif_tuple(start_time),
        UtcDateTime.to_nif_tuple(end_time),
        step,
        tolerance
      )
      |> decode_events()
    end
  end

  # --- marshalling ----------------------------------------------------------

  defp station_parts({_lat, _lon, _alt} = station),
    do: Numbers.finite_vec3(station, on_error: fn _ -> {:invalid_input, :station} end)

  defp station_parts(%{latitude_deg: lat, longitude_deg: lon, altitude_km: alt}), do: station_parts({lat, lon, alt})

  defp event_option(opts, key) do
    Numbers.finite_float(Keyword.get(opts, key, CoreDefaults.get(:moon_events, key)),
      on_error: fn _ -> {:invalid_option, key} end
    )
  end

  defp decode_az_el({:ok, {azimuth_deg, elevation_deg, range_km}}),
    do: {:ok, %{azimuth_deg: azimuth_deg, elevation_deg: elevation_deg, range_km: range_km}}

  defp decode_az_el({:error, _reason} = err), do: err

  defp decode_events({:ok, rows}) do
    {:ok,
     Enum.map(rows, fn {unix_us, kind, elevation_deg} ->
       %{time: DateTime.from_unix!(unix_us, :microsecond), kind: kind, elevation_deg: elevation_deg}
     end)}
  end

  defp decode_events({:error, _reason} = err), do: err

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

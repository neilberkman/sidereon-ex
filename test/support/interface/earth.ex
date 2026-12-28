defmodule Sidereon.Interface.Earth do
  @moduledoc "The shared calls for time, frames, geodesy, the geoid and the troposphere."

  import Sidereon.Interface.Case

  alias Sidereon.Coordinates
  alias Sidereon.Frame
  alias Sidereon.Geodesic
  alias Sidereon.Geoid
  alias Sidereon.GNSS.Time
  alias Sidereon.GNSS.Time.Instant
  alias Sidereon.GNSS.Time.Iso8601
  alias Sidereon.GNSS.Troposphere

  @radians_per_degree :math.pi() / 180.0

  def calls do
    %{
      "time.scale_offset" => &scale_offset/2,
      "time.scales" => &scales/2,
      "time.j2000_seconds" => &j2000_seconds/2,
      "time.parse_iso8601" => &parse_iso8601/2,
      "time.format_iso8601" => &format_iso8601/2,
      "time.from_gnss_week" => &from_gnss_week/2,
      "time.to_gnss_week" => &to_gnss_week/2,
      "frames.sidereal_time" => &sidereal_time/2,
      "frames.teme_to_gcrs" => &teme_to_gcrs/2,
      "frames.gcrs_to_itrs" => &gcrs_to_itrs/2,
      "frames.itrs_to_gcrs" => &itrs_to_gcrs/2,
      "geodetic.to_itrf" => &to_itrf/2,
      "geodetic.from_itrf" => &from_itrf/2,
      "geodesic.inverse" => &inverse/2,
      "geodesic.direct" => &direct/2,
      "geoid.undulation" => &undulation/2,
      "troposphere.zenith_delay" => &zenith_delay/2,
      "troposphere.slant_delay" => &slant_delay/2
    }
  end

  defp scale_offset(input, _options) do
    [from, to] = [input["from"], input["to"]]

    offset =
      if stated?(input, "utc_julian_date"),
        do: Time.timescale_offset_at(from, to, number(input["utc_julian_date"])),
        else: Time.timescale_offset(from, to)

    case offset do
      {:ok, seconds} -> {:ok, %{"offset_s" => bits(seconds)}}
      {:error, reason} -> refusal(reason, %{epoch_required: "utc_julian_date"}, %{unsupported: "unsupported"})
    end
  end

  # The scales of a calendar time are taken from its text, which can state a leap second.
  defp scales(input, _options) do
    with {:ok, parsed} <- Iso8601.parse_datetime(text(input["time"]), "UTC"),
         {:ok, scales} <- Iso8601.to_time_scales(parsed) do
      {:ok,
       %{
         "jd_whole" => bits(scales.jd_whole),
         "ut1_fraction" => bits(scales.ut1_fraction),
         "tt_fraction" => bits(scales.tt_fraction),
         "tdb_fraction" => bits(scales.tdb_fraction),
         "ut1_in_table" => scales.ut1_degraded == nil
       }}
    else
      {:error, reason} -> refusal({:invalid_input, "time", reason})
    end
  end

  defp text(time) do
    "UTC" = time["scale"]
    [year, month, day, hour, minute] = time["civil"]
    [year | rest] = [pad(year, 4) | Enum.map([month, day, hour, minute], &pad(&1, 2))]
    [month, day, hour, minute] = rest
    [whole, fraction] = time["second"] |> number() |> Float.to_string() |> String.split(".")
    "#{year}-#{month}-#{day}T#{hour}:#{minute}:#{String.pad_leading(whole, 2, "0")}.#{fraction}"
  end

  defp pad(value, count), do: value |> Integer.to_string() |> String.pad_leading(count, "0")

  defp j2000_seconds(input, _options) do
    # The result has no conversion, so it is the same number on every scale.
    case Time.epoch_to_j2000_seconds_fractional(civil(input["time"], ["TT", "GPST"])) do
      {:ok, seconds} -> {:ok, %{"j2000_s" => bits(seconds)}}
      {:error, reason} -> refusal(reason)
    end
  end

  defp from_gnss_week(input, _options) do
    with {:ok, instant} <- Instant.from_gnss_week(input["scale"], input["week"], number(input["time_of_week_s"])),
         {:ok, %{date: {year, month, day}, time: {hour, minute, second}}} <- Instant.to_calendar(instant) do
      {:ok, %{"civil" => [year, month, day, hour, minute], "second" => bits(second)}}
    else
      {:error, reason} -> conversion_refusal(reason)
    end
  end

  defp to_gnss_week(input, _options) do
    time = input["time"]

    with {:ok, instant} <- Instant.from_calendar(time["scale"], civil(time)),
         {:ok, %{week: week, tow_s: tow_s}} <- Instant.to_gnss_week(instant) do
      {:ok, %{"week" => week, "time_of_week_s" => bits(tow_s)}}
    else
      {:error, reason} -> conversion_refusal(reason)
    end
  end

  defp conversion_refusal(%{field: field} = reason),
    do: {:error, "invalid_input", if(field == "tow_s", do: "time_of_week_s", else: field), reason}

  defp sidereal_time(input, _options) do
    case Coordinates.sidereal_time(civil(input["time"], "UTC")) do
      {:ok, %{mean_rad: mean, apparent_rad: apparent}} ->
        {:ok, %{"mean_rad" => bits(mean), "apparent_rad" => bits(apparent)}}

      {:error, reason} ->
        frame_refusal(reason)
    end
  end

  defp parse_iso8601(input, options) do
    opts = options(options, %{"require_utc_designator" => :require_utc_designator})

    case Iso8601.parse_datetime(input["text"], input["scale"], opts) do
      {:ok, time} ->
        second = time.second + time.attosecond / 1.0e18
        {:ok, %{"civil" => [time.year, time.month, time.day, time.hour, time.minute], "second" => bits(second)}}

      {:error, reason} ->
        {:error, "parse", nil, reason}
    end
  end

  defp format_iso8601(input, _options) do
    time = input["time"]
    "UTC" = time["scale"]
    [year, month, day, hour, minute] = time["civil"]
    instant = {:utc_civil, year, month, day, hour, minute, number(time["second"])}

    case Iso8601.format_fixed(instant, input["fractional_digits"]) do
      {:ok, text} -> {:ok, %{"text" => text}}
      {:error, %{kind: :invalid_precision} = reason} -> {:error, "invalid_input", "fractional_digits", reason}
      {:error, reason} -> {:error, "invalid_input", nil, reason}
    end
  end

  defp triple(values), do: values |> numbers() |> List.to_tuple()

  defp teme_to_gcrs(input, _options) do
    state = %{position: triple(input["position_km"]), velocity: triple(input["velocity_km_s"])}

    case Coordinates.teme_to_gcrs(state, civil(input["time"], "UTC"), skyfield_compat: input["skyfield_arithmetic"]) do
      %{position: position, velocity: velocity} ->
        {:ok, %{"position_km" => bits(position), "velocity_km_s" => bits(velocity)}}
    end
  rescue
    error in [ArgumentError, ErlangError] -> frame_refusal(error)
  end

  defp gcrs_to_itrs(input, _options), do: convert(input, :gcrs, :itrs, skyfield_compat: input["skyfield_arithmetic"])
  defp itrs_to_gcrs(input, _options), do: convert(input, :itrs, :gcrs, [])

  defp convert(input, from, to, opts) do
    case Coordinates.convert_position(triple(input["position_km"]), from, to, civil(input["time"], "UTC"), opts) do
      {:ok, %{position_km: position}} -> {:ok, %{"position_km" => bits(position)}}
      {:error, reason} -> frame_refusal(reason)
    end
  end

  defp frame_refusal(%ErlangError{original: reason}), do: frame_refusal(reason)
  defp frame_refusal(%ArgumentError{} = error), do: {:error, "invalid_input", nil, error}
  defp frame_refusal(%{kind: :ut1_outside_coverage} = reason), do: {:error, "unsupported", nil, reason}
  defp frame_refusal(%{detail: %{field: field}} = reason), do: {:error, "invalid_input", to_string(field), reason}
  defp frame_refusal(reason), do: refusal(reason, %{}, %{ut1_outside_coverage: "unsupported"})

  defp to_itrf(input, _options) do
    geodetic = %Frame.Wgs84Geodetic{
      lat_rad: number(input["latitude_rad"]),
      lon_rad: number(input["longitude_rad"]),
      height_m: number(input["height_m"])
    }

    case Frame.geodetic_to_itrf(geodetic) do
      {:ok, position} -> {:ok, %{"position_m" => bits([position.x_m, position.y_m, position.z_m])}}
      {:error, reason} -> {:error, "invalid_input", nil, reason}
    end
  end

  defp from_itrf(input, _options) do
    [x, y, z] = numbers(input["position_m"])

    case Frame.itrf_to_geodetic(%Frame.ItrfPositionM{x_m: x, y_m: y, z_m: z}) do
      {:ok, geodetic} ->
        {:ok,
         %{
           "latitude_rad" => bits(geodetic.lat_rad),
           "longitude_rad" => bits(geodetic.lon_rad),
           "height_m" => bits(geodetic.height_m)
         }}

      {:error, reason} ->
        {:error, "invalid_input", nil, reason}
    end
  end

  defp inverse(input, _options) do
    points = for name <- ~w(latitude_1_deg longitude_1_deg latitude_2_deg longitude_2_deg), do: number(input[name])

    geodesic(apply(Geodesic, :inverse, points), %{
      s12_m: "distance_m",
      azi1_deg: "azimuth_1_deg",
      azi2_deg: "azimuth_2_deg"
    })
  end

  defp direct(input, _options) do
    start = for name <- ~w(latitude_1_deg longitude_1_deg azimuth_1_deg distance_m), do: number(input[name])

    geodesic(apply(Geodesic, :direct, start), %{
      lat2_deg: "latitude_2_deg",
      lon2_deg: "longitude_2_deg",
      azi2_deg: "azimuth_2_deg"
    })
  end

  defp geodesic({:ok, values}, names),
    do: {:ok, Map.new(names, fn {key, name} -> {name, bits(Map.fetch!(values, key))} end)}

  defp geodesic({:error, %{field: field} = reason}, _names) do
    names = %{
      "lat1_deg" => "latitude_1_deg",
      "lon1_deg" => "longitude_1_deg",
      "lat2_deg" => "latitude_2_deg",
      "lon2_deg" => "longitude_2_deg"
    }

    {:error, "invalid_input", Map.get(names, field, field), reason}
  end

  defp undulation(input, _options) do
    undulation = Geoid.egm96_undulation(number(input["latitude_rad"]), number(input["longitude_rad"]))
    {:ok, %{"undulation_m" => bits(undulation)}}
  end

  defp weather(input) do
    for name <- [:pressure_hpa, :temperature_k, :relative_humidity],
        into: %{},
        do: {name, number(input[to_string(name)])}
  end

  # The function takes no longitude, which has no influence on the zenith delay.
  defp zenith_delay(input, _options) do
    _longitude = input["longitude_deg"]

    case Troposphere.zenith_delay(number(input["latitude_deg"]), number(input["height_m"]), weather(input)) do
      {:ok, delay} -> {:ok, %{"dry_m" => bits(delay.dry_m), "wet_m" => bits(delay.wet_m)}}
      {:error, reason} -> refusal(reason)
    end
  end

  defp slant_delay(input, _options) do
    [elevation, latitude, longitude, height] =
      for name <- ~w(elevation_deg latitude_deg longitude_deg height_m), do: number(input[name])

    case Troposphere.slant_delay(elevation, latitude, longitude, height, weather(input), civil(input["time"], "GPST")) do
      {:ok, delay} -> {:ok, %{"delay_m" => bits(delay)}}
      {:error, reason} -> refusal(reason)
    end
  end

  @doc "Degrees as radians, in the way the shared cases state it."
  def radians(degrees), do: number(degrees) * @radians_per_degree
end

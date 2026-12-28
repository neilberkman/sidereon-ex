defmodule Sidereon.Interface.Geometry do
  @moduledoc "The shared calls for orbital elements, relative states, conjunctions, seasons, eclipses and Doppler shifts."

  import Sidereon.Interface.Case

  alias Sidereon.Astro.Almanac
  alias Sidereon.Astro.Relative
  alias Sidereon.Collision
  alias Sidereon.Doppler
  alias Sidereon.Eclipse
  alias Sidereon.OrbitalElements

  def calls do
    %{
      "elements.from_state" => &from_state/2,
      "elements.to_state" => &to_state/2,
      "relative.state" => &relative_state/2,
      "conjunction.collision_probability" => &collision_probability/2,
      "almanac.seasons" => &seasons/2,
      "events.eclipse_status" => &eclipse_status/2,
      "doppler.range_rate" => &range_rate/2
    }
  end

  defp triple(values), do: values |> numbers() |> List.to_tuple()

  defp mu(options), do: if(stated?(options, "mu_km3_s2"), do: [number(options["mu_km3_s2"])], else: [])

  defp from_state(input, options) do
    case apply(OrbitalElements, :rv2coe, [triple(input["position_km"]), triple(input["velocity_km_s"]) | mu(options)]) do
      {:ok, elements} ->
        {:ok,
         %{
           "semi_latus_rectum_km" => bits(elements.p),
           "semi_major_axis_km" => bits(elements.a),
           "eccentricity" => bits(elements.ecc),
           "inclination_rad" => bits(elements.incl),
           "right_ascension_rad" => bits(elements.raan),
           "argument_of_perigee_rad" => bits(elements.argp),
           "true_anomaly_rad" => bits(elements.nu)
         }}

      {:error, reason} ->
        {:error, "invalid_input", nil, reason}
    end
  end

  defp to_state(input, options) do
    [semi_latus_rectum, eccentricity] = [number(input["semi_latus_rectum_km"]), number(input["eccentricity"])]

    # The conversion does not read the semi-major axis, and for this orbit type none of the last three angles.
    elements = %OrbitalElements{
      p: semi_latus_rectum,
      a: semi_latus_rectum / (1.0 - eccentricity * eccentricity),
      ecc: eccentricity,
      incl: number(input["inclination_rad"]),
      raan: number(input["right_ascension_rad"]),
      argp: number(input["argument_of_perigee_rad"]),
      nu: number(input["true_anomaly_rad"]),
      arglat: nil,
      truelon: nil,
      lonper: nil,
      orbit_type: :elliptical_inclined
    }

    case apply(OrbitalElements, :coe2rv, [elements | mu(options)]) do
      {:ok, state} -> {:ok, %{"position_km" => bits(state.position_km), "velocity_km_s" => bits(state.velocity_km_s)}}
      {:error, reason} -> {:error, "invalid_input", nil, reason}
    end
  end

  defp relative_state(input, _options) do
    [chief, deputy] =
      for name <- ["chief", "deputy"] do
        # Both states are of the same time, which the result does not depend on.
        %Relative.State{
          epoch_tdb_seconds: 0.0,
          position_km: triple(input[name]["position_km"]),
          velocity_km_s: triple(input[name]["velocity_km_s"])
        }
      end

    case Relative.relative_state(chief, deputy) do
      {:ok, state} -> {:ok, %{"position_km" => bits(state.position_km), "velocity_km_s" => bits(state.velocity_km_s)}}
      {:error, reason} -> refusal(reason)
    end
  end

  @methods %{"alfano_2005" => :alfano_2005, "foster_numerical" => :numerical, "foster_equal_area" => :equal_area}

  defp collision_probability(input, options) do
    params =
      for {name, keys} <- [{"object_1", {:r1, :v1, :cov1}}, {"object_2", {:r2, :v2, :cov2}}],
          {position, velocity, covariance} = keys,
          stated = input[name],
          pair <- [
            {position, triple(stated["position_km"])},
            {velocity, triple(stated["velocity_km_s"])},
            {covariance, Enum.map(stated["covariance_km2"], &numbers/1)}
          ],
          into: %{hard_body_radius_km: number(input["hard_body_radius_km"])},
          do: pair

    case Collision.probability(params, options(options, %{"method" => &[method: Map.fetch!(@methods, &1)]})) do
      {:ok, result} ->
        {:ok,
         %{
           "probability" => bits(result.pc),
           "miss_distance_km" => bits(result.miss_km),
           "relative_speed_km_s" => bits(result.relative_speed_km_s)
         }}

      {:error, reason} ->
        refusal(reason, %{not_positive: "hard_body_radius_km"}, %{"zero relative velocity" => "no_solution"})
    end
  end

  defp seasons(input, options) do
    opts = options(options, %{"step_s" => :step_seconds, "time_tolerance_s" => :time_tolerance_seconds})

    case Almanac.seasons({utc(input["start"]), utc(input["end"])}, opts) do
      {:ok, events} ->
        {:ok,
         %{
           "kinds" => Enum.map(events, &to_string(&1.kind)),
           "times_unix_us" => Enum.map(events, & &1.unix_microseconds)
         }}

      {:error, reason} ->
        refusal(reason)
    end
  end

  defp eclipse_status(input, _options) do
    [satellite, sun] = [triple(input["satellite_position_km"]), triple(input["sun_position_km"])]

    {:ok,
     %{
       "status" => satellite |> Eclipse.status(sun) |> to_string(),
       "shadow_fraction" => bits(Eclipse.shadow_fraction(satellite, sun))
     }}
  end

  defp range_rate(input, _options) do
    station = input["station"]

    station = %{
      latitude: number(station["latitude_deg"]),
      longitude: number(station["longitude_deg"]),
      altitude_m: number(station["altitude_m"])
    }

    state = %{position: triple(input["position_km"]), velocity: triple(input["velocity_km_s"])}
    shift = Doppler.shift(state, civil(input["time"], "UTC"), station, number(input["frequency_hz"]))
    {:ok, %{"range_rate_km_s" => bits(shift.range_rate_km_s), "doppler_hz" => bits(shift.doppler_hz)}}
  end
end

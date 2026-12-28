defmodule Sidereon.Interface.Messages do
  @moduledoc "The shared calls for NMEA and RTCM messages, orbit data messages and element sets."

  import Sidereon.Interface.Case

  alias Sidereon.CCSDS.CDM
  alias Sidereon.CCSDS.OEM
  alias Sidereon.CCSDS.OPM
  alias Sidereon.Format.OMM
  alias Sidereon.Format.TLE
  alias Sidereon.GNSS.NMEA
  alias Sidereon.GNSS.RTCM

  @gga_fields %{
    "talker" => :talker,
    "second_of_day" => :time_seconds_of_day,
    "latitude_deg" => :latitude_deg,
    "longitude_deg" => :longitude_deg,
    "satellites_used" => :satellites_used,
    "hdop" => :hdop,
    "altitude_m" => :altitude_msl_m,
    "geoid_separation_m" => :geoid_separation_m
  }

  def calls do
    %{
      "nmea.read" => &nmea_read/2,
      "nmea.write_gga" => &write_gga/2,
      "rtcm.decode_station" => &decode_station/2,
      "oem.read" => &oem/2,
      "opm.read" => &opm/2,
      "cdm.read" => &cdm/2,
      "omm.read" => &omm/2,
      "tle.read" => &tle/2
    }
  end

  defp nmea_read(input, _options) do
    case NMEA.parse(file(input["log"])) do
      {:ok, read} ->
        fixes = for %{kind: :gga, body: body} <- read.sentences, do: body

        {:ok,
         %{
           "sentence_count" => length(read.sentences),
           "skipped_count" => length(read.diagnostics.skips),
           "gga_latitude_deg" => bits(Enum.map(fixes, &degrees(&1.latitude))),
           "gga_longitude_deg" => bits(Enum.map(fixes, &degrees(&1.longitude))),
           "gga_altitude_m" => bits(Enum.map(fixes, & &1.altitude_msl_m)),
           "gga_quality" => Enum.map(fixes, & &1.quality),
           "gga_satellites_used" => Enum.map(fixes, & &1.satellites_used)
         }}

      {:error, reason} ->
        {:error, "parse", nil, reason}
    end
  end

  defp degrees(nil), do: nil
  defp degrees(coordinate), do: coordinate.degrees_float

  defp write_gga(input, _options) do
    case NMEA.write_gga([quality: 1] ++ options(input, @gga_fields)) do
      {:ok, sentence} -> {:ok, %{"sentence" => String.trim_trailing(sentence)}}
      {:error, reason} -> refusal(reason)
    end
  end

  defp decode_station(input, _options) do
    with {:ok, frame} <- input["frame_hex"] |> Base.decode16!(case: :mixed) |> RTCM.decode_frame(),
         {:ok, {:station_coordinates, station}} <- RTCM.decode_message(frame.body) do
      {:ok,
       %{
         "message_number" => station.message_number,
         "station_id" => station.reference_station_id,
         "position_m" => bits([station.x_m, station.y_m, station.z_m]),
         "antenna_height_m" => bits(station.antenna_height_m)
       }}
    else
      {:error, reason} -> {:error, "parse", nil, reason}
    end
  end

  defp read(module, input, values) do
    case module.parse(file(input["message"])) do
      {:ok, message} -> {:ok, values.(message)}
      {:error, reason} -> {:error, "parse", nil, reason}
    end
  end

  defp oem(input, _options) do
    read(OEM, input, fn message ->
      [segment | _others] = message.segments

      %{
        "segment_count" => length(message.segments),
        "object_id" => segment.metadata.object_id,
        "ref_frame" => segment.metadata.ref_frame,
        "time_system" => segment.metadata.time_system,
        "epochs" => Enum.map(segment.states, & &1.epoch),
        "positions_km" => Enum.map(segment.states, &bits(&1.position_km)),
        "velocities_km_s" => Enum.map(segment.states, &bits(&1.velocity_km_s)),
        "covariance_count" => length(segment.covariances)
      }
    end)
  end

  defp opm(input, _options) do
    read(OPM, input, fn message ->
      %{
        "object_id" => message.metadata.object_id,
        "ref_frame" => message.metadata.ref_frame,
        "time_system" => message.metadata.time_system,
        "epoch" => message.state.epoch,
        "position_km" => bits(message.state.position_km),
        "velocity_km_s" => bits(message.state.velocity_km_s),
        "mass_kg" => bits(message.spacecraft && message.spacecraft.mass_kg),
        "maneuver_count" => length(message.maneuvers)
      }
    end)
  end

  defp cdm(input, _options) do
    read(CDM, input, fn message ->
      {position, velocity} = message.object1.state

      %{
        "message_id" => message.message_id,
        "tca" => message.tca |> DateTime.to_naive() |> NaiveDateTime.to_iso8601(),
        "miss_distance_m" => bits(message.miss_distance_m),
        "relative_speed_m_s" => bits(message.relative_speed_m_s),
        "collision_probability" => bits(message.collision_probability),
        "object_1_name" => message.object1.object_name,
        "object_2_name" => message.object2.object_name,
        "object_1_position_km" => bits(position),
        "object_1_velocity_km_s" => bits(velocity),
        "object_1_covariance_rtn_m2" => bits(message.object1.covariance_rtn)
      }
    end)
  end

  defp omm(input, _options) do
    read(OMM, input, fn message ->
      epoch = message.epoch

      %{
        "object_name" => message.object_name,
        "object_id" => message.object_id,
        "norad_cat_id" => message.norad_cat_id,
        "epoch" =>
          Enum.map(~w(year month day hour minute second microsecond)a, fn field -> Map.fetch!(epoch, field) end),
        "mean_motion_rev_per_day" => bits(message.mean_motion),
        "eccentricity" => bits(message.eccentricity),
        "inclination_deg" => bits(message.inclination_deg),
        "right_ascension_deg" => bits(message.ra_of_asc_node_deg),
        "argument_of_perigee_deg" => bits(message.arg_of_pericenter_deg),
        "mean_anomaly_deg" => bits(message.mean_anomaly_deg),
        "bstar" => bits(message.bstar)
      }
    end)
  end

  defp tle(input, _options) do
    case TLE.parse_with_warnings(input["line_1"], input["line_2"]) do
      {:ok, elements, warnings} ->
        epoch = elements.epoch
        new_year = DateTime.new!(Date.new!(epoch.year, 1, 1), ~T[00:00:00.000000])

        {:ok,
         %{
           "catalog_number" => elements.catalog_number,
           "epoch_year" => epoch.year,
           "epoch_day_of_year" => bits(1 + DateTime.diff(epoch, new_year, :microsecond) / 86_400_000_000),
           "mean_motion_rev_per_day" => bits(elements.mean_motion),
           "eccentricity" => bits(elements.eccentricity),
           "inclination_deg" => bits(elements.inclination_deg),
           "right_ascension_deg" => bits(elements.raan_deg),
           "argument_of_perigee_deg" => bits(elements.arg_perigee_deg),
           "mean_anomaly_deg" => bits(elements.mean_anomaly_deg),
           "bstar" => bits(elements.bstar),
           "checksum_warning_count" => length(warnings)
         }}

      {:error, reason} ->
        {:error, "parse", nil, reason}
    end
  end
end

defmodule Sidereon.Interface.Orbits do
  @moduledoc "The shared calls for SGP4, passes and the propagation of states and covariances."

  import Sidereon.Interface.Case

  alias Sidereon.Elements
  alias Sidereon.ExactPass
  alias Sidereon.Format.TLE
  alias Sidereon.Passes
  alias Sidereon.Propagator
  alias Sidereon.SGP4

  @modes %{"mode" => &__MODULE__.mode/1}

  def calls do
    %{
      "sgp4.propagate" => &propagate/2,
      "sgp4.propagate_minutes" => &propagate_minutes/2,
      "passes.look_angle" => &look_angle/2,
      "passes.find" => &find/2,
      "passes.find_elements" => &find_elements/2,
      "propagation.state" => &state/2,
      "propagation.covariance" => &covariance/2
    }
  end

  def mode("improved"), do: [opsmode: :improved]
  def mode("afspc"), do: [opsmode: :afspc]

  defp tle(input) do
    [first, second] = input["tle"]

    case TLE.parse(first, second) do
      {:ok, elements} -> {:ok, elements}
      {:error, reason} -> {:error, "parse", nil, reason}
    end
  end

  defp teme({:ok, state}), do: {:ok, %{"position_km" => bits(state.position), "velocity_km_s" => bits(state.velocity)}}

  defp teme({:error, reason}), do: {:error, "propagation", nil, reason}

  # `propagate/2` has no mode; the batch call takes it, with minutes since the epoch.
  defp propagate(input, _options) do
    time = utc(input["time"])
    with {:ok, elements} <- tle(input), do: elements |> SGP4.propagate(time) |> teme()
  end

  defp propagate_minutes(input, options) do
    minutes = number(input["minutes_since_epoch"])

    with {:ok, elements} <- tle(input) do
      {:ok, [arc]} = SGP4.propagate_batch([elements], [minutes], options(options, @modes))

      case arc do
        {:ok, [state]} -> teme({:ok, state})
        {:error, reason} -> teme({:error, reason})
      end
    end
  end

  # A member that the case leaves out is not in the map either.
  defp station(stated) do
    for {name, key} <- [{"latitude_deg", :latitude}, {"longitude_deg", :longitude}, {"altitude_m", :altitude_m}],
        stated?(stated, name),
        into: %{},
        do: {key, number(stated[name])}
  end

  defp look_angle(input, options) do
    with {:ok, elements} <- tle(input) do
      case Passes.look_angle_at_instant(
             elements,
             utc(input["time"]),
             station(input["station"]),
             options(options, @modes)
           ) do
        {:ok, angle} ->
          {:ok,
           %{
             "azimuth_deg" => bits(angle.azimuth),
             "elevation_deg" => bits(angle.elevation),
             "range_km" => bits(angle.range_km)
           }}

        {:error, reason} ->
          pass_refusal(reason)
      end
    end
  end

  defp find(input, options) do
    with {:ok, elements} <- tle(input), do: passes(elements, input, options)
  end

  defp find_elements(input, options) do
    # The struct has the fields of a TLE; those that the case does not state are `nil`.
    elements =
      struct(
        Elements,
        options(input["elements"], %{
          "epoch" => &[epoch: utc(&1)],
          "bstar" => :bstar,
          "eccentricity" => :eccentricity,
          "inclination_deg" => :inclination_deg,
          "right_ascension_deg" => :raan_deg,
          "argument_of_perigee_deg" => :arg_perigee_deg,
          "mean_anomaly_deg" => :mean_anomaly_deg,
          "mean_motion_rev_per_day" => :mean_motion
        })
      )

    passes(elements, input, options)
  end

  defp passes(elements, input, options) do
    opts =
      options(
        options,
        Map.merge(@modes, %{
          "elevation_mask_deg" => :elevation_mask_deg,
          "step_s" => :step_seconds,
          "time_tolerance_s" => :time_tolerance_seconds
        })
      )

    [start_time, end_time] = [utc(input["start"]), utc(input["end"])]

    case Passes.predict_exact(elements, station(input["station"]), start_time, end_time, opts) do
      {:ok, passes} ->
        utc =
          Enum.map(passes, fn pass ->
            {:ok, pass} = ExactPass.to_utc_pass(pass)
            pass
          end)

        times = fn key -> Enum.map(utc, &(&1 |> Map.fetch!(key) |> DateTime.to_unix(:microsecond))) end

        {:ok,
         %{
           "count" => length(passes),
           "rise_unix_us" => times.(:rise),
           "culmination_unix_us" => times.(:max_elevation_time),
           "set_unix_us" => times.(:set),
           "max_elevation_deg" => bits(Enum.map(passes, & &1.max_elevation_deg))
         }}

      {:error, reason} ->
        pass_refusal(reason)
    end
  end

  defp pass_refusal(reason) do
    fields = %{
      :sgp4 => "elements",
      :raan_deg => "right_ascension_deg",
      :arg_perigee_deg => "argument_of_perigee_deg",
      :mean_motion => "mean_motion_rev_per_day",
      :latitude => "latitude_deg",
      :longitude => "longitude_deg",
      :step_seconds => "step_s",
      :time_tolerance_seconds => "time_tolerance_s",
      :start_time => "start",
      :end_time => "end",
      "coarse_step_seconds" => "step_s",
      "time_tolerance_seconds" => "time_tolerance_s",
      "start_time" => "start",
      "end_time" => "end"
    }

    refusal(reason, fields, %{ut1_outside_coverage: "unsupported"})
  end

  defp epoch(input),
    do: if(stated?(input, "epoch_tdb_j2000_s"), do: [epoch_tdb_seconds: number(input["epoch_tdb_j2000_s"])], else: [])

  defp forces do
    %{
      "force_model" => fn
        "two_body" -> [forces: [:twobody]]
        "two_body_j2" -> [forces: [:twobody_j2]]
      end,
      "mu_km3_s2" => :mu_km3_s2
    }
  end

  defp initial(input),
    do: {List.to_tuple(numbers(input["position_km"])), List.to_tuple(numbers(input["velocity_km_s"]))}

  # The state of `propagate_state/3` holds its epoch, and that of `propagate/3` has it
  # as an option, which can be left out.
  defp state(input, options) do
    [times, opts] = [numbers(input["times_tdb_j2000_s"]), options(options, forces())]

    case epoch(input) do
      [epoch_tdb_seconds: epoch] ->
        states(epoch, initial(input), times, opts)

      [] ->
        {:error, reason} = Propagator.propagate(initial(input), hd(times), opts)
        propagation_refusal(reason)
    end
  end

  defp states(epoch, {position, velocity}, times, opts) do
    case Propagator.propagate_state({epoch, position, velocity}, times, opts) do
      {:ok, states} ->
        {:ok,
         %{
           "positions_km" => Enum.map(states, fn {_epoch, position, _velocity} -> bits(position) end),
           "velocities_km_s" => Enum.map(states, fn {_epoch, _position, velocity} -> bits(velocity) end)
         }}

      {:error, %{detail: %{reason: reason}}} ->
        propagation_refusal(reason)

      {:error, reason} ->
        propagation_refusal(reason)
    end
  end

  defp covariance(input, options) do
    [initial, times] = [initial(input), numbers(input["times_tdb_j2000_s"])]
    rows = Enum.map(input["covariance"], &numbers/1)

    opts =
      epoch(input) ++
        [input_frame: input["covariance_frame"]] ++
        options(
          options,
          Map.merge(forces(), %{"process_noise_km2_s3" => &process_noise/1, "output_frame" => :output_frame})
        )

    case Propagator.propagate_covariance(initial, rows, times, opts) do
      {:ok, nodes} ->
        last = List.last(nodes)

        {:ok,
         %{
           "last_covariance" => Enum.map(last.covariance, &bits/1),
           "last_position_km" => bits(last.state.position_km)
         }}

      {:error, reason} ->
        propagation_refusal(reason)
    end
  catch
    refusal -> refusal
  end

  # The three components are the places of one tuple, which cannot be written without one
  # of them.
  defp process_noise(stated) do
    components =
      for name <- ~w(radial transverse normal), do: {name, number(stated[name])}

    for {name, nil} <- components, do: throw({:error, "invalid_input", name, :not_stated})
    components = Enum.map(components, fn {_name, density} -> density end)
    [process_noise: List.to_tuple([:rtn_acceleration_psd | components])]
  end

  defp propagation_refusal(%{kind: kind}), do: propagation_refusal(kind)

  # The refusals of a covariance are texts of the engine, or name the property it lacks.
  defp propagation_refusal("Invalid input: " <> _ = reason), do: {:error, "invalid_input", nil, reason}
  defp propagation_refusal(:asymmetric), do: {:error, "invalid_input", nil, :asymmetric}

  defp propagation_refusal(reason) do
    refused = [:missing_field, :invalid_option, :unsupported_option, :invalid_input, :invalid_double, :input]
    tag = if is_tuple(reason), do: elem(reason, 0), else: reason

    kinds =
      cond do
        tag in refused -> %{}
        tag == :ut1_outside_coverage -> %{tag => "unsupported"}
        true -> %{tag => "propagation"}
      end

    refusal(reason, %{epoch_tdb_seconds: "epoch_tdb_j2000_s"}, kinds)
  end
end

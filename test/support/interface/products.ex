defmodule Sidereon.Interface.Products do
  @moduledoc "The shared calls for precise and broadcast ephemerides, biases and the ionosphere."

  import Sidereon.Interface.Case

  alias Sidereon.GNSS.Bias
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Ionosphere
  alias Sidereon.GNSS.IonosphereFree
  alias Sidereon.GNSS.RINEX.Clock
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SP3

  @combine %{"mean" => :mean, "median" => :median, "precedence" => :precedence}
  @scopes %{"cell" => :cell, "satellite_arc" => :satellite_arc}

  @absent %{
    no_clock: "not_found",
    unknown_satellite: "not_found",
    absent: "not_found",
    no_ephemeris: "not_found",
    epoch_out_of_range: "not_found",
    outside_coverage: "not_found",
    out_of_coverage: "not_found"
  }

  def calls do
    %{
      "sp3.read" => &sp3_read/2,
      "sp3.position" => &sp3_position/2,
      "sp3.merge" => &sp3_merge/2,
      "broadcast.read" => &broadcast_read/2,
      "broadcast.position" => &broadcast_position/2,
      "rinex_clock.value" => &clock_value/2,
      "rinex_obs.pseudoranges" => &pseudoranges/2,
      "combinations.ionosphere_free" => &ionosphere_free/2,
      "ionex.slant_delay" => &ionex_delay/2,
      "bias.code_osb" => &code_osb/2,
      "bias.code_dcb" => &code_dcb/2,
      "bias.phase_osb" => &phase_osb/2,
      "ionosphere.klobuchar_delay" => &klobuchar_delay/2,
      "ionosphere.galileo_nequick_delay" => &nequick_delay/2
    }
  end

  defp sp3(input) do
    case SP3.parse(file(input)) do
      {:ok, product} -> {:ok, product}
      {:error, reason} -> {:error, "parse", nil, reason}
    end
  end

  def navigation(input) do
    case Broadcast.parse(file(input["navigation"])) do
      {:ok, broadcast} -> {:ok, broadcast}
      {:error, reason} -> {:error, "parse", nil, reason}
    end
  end

  defp state(state), do: %{"position_m" => bits([state.x_m, state.y_m, state.z_m]), "clock_s" => bits(state.clock_s)}

  defp satellites(product) do
    0..(SP3.epoch_count(product) - 1)//1
    |> Enum.flat_map(fn index ->
      {:ok, states} = SP3.states_at(product, index)
      Enum.map(states, fn {satellite, _state} -> satellite end)
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp sp3_read(input, _options) do
    with {:ok, product} <- sp3(input["product"]) do
      header = SP3.header(product)

      {:ok,
       %{
         "epoch_count" => SP3.epoch_count(product),
         "satellites" => satellites(product),
         "time_scale" => product.time_scale,
         "coordinate_system" => header.coordinate_system,
         "agency" => header.agency,
         "epoch_interval_s" => bits(header.epoch_interval_s),
         "skipped_records" => SP3.skipped_records(product)
       }}
    end
  end

  defp sp3_position(input, _options) do
    [satellite, time] = [input["satellite"], input["time"]]

    with {:ok, product} <- sp3(input["product"]) do
      case SP3.position(product, satellite, civil(time, product.time_scale)) do
        {:ok, state} -> {:ok, state(state)}
        {:error, reason} -> refusal(reason, %{}, @absent)
      end
    end
  end

  defp sp3_merge(input, options) do
    opts =
      options(options, %{
        "position_tolerance_m" => :position_tolerance_m,
        "clock_tolerance_s" => :clock_tolerance_s,
        "min_agree" => :min_agree,
        "clock_min_common" => :clock_min_common,
        "combine" => &[combine: Map.fetch!(@combine, &1)],
        "precedence_scope" => &[precedence_scope: Map.fetch!(@scopes, &1)],
        "outlier_reject" => &[outlier_reject: outlier_reject(&1)],
        "target_epoch_interval_s" => :epoch_interval_s,
        "systems" => :systems
      })

    products =
      Enum.map(input["products"], fn product ->
        {:ok, product} = sp3(product)
        product
      end)

    sample = input["sample"]
    sample = sample && {sample["satellite"], sample["epoch_index"]}

    case SP3.merge(products, opts) do
      {:ok, product, report} ->
        with {:ok, sample} <- merge_sample(product, sample),
             do: {:ok, Map.merge(merge_values(product, report), sample)}

      # Of the two limits the error holds the stated one.
      {:error, {:invalid_outlier_reject, %{position_m: _limit} = stated} = reason}
      when not is_map_key(stated, :clock_ns) ->
        {:error, "invalid_input", "clock_tolerance_s", reason}

      {:error, reason} ->
        refusal(reason, %{epoch_interval_s: "target_epoch_interval_s"})
    end
  end

  defp outlier_reject(stated) do
    options(stated, %{
      "position_tolerance_m" => :position_m,
      "clock_tolerance_s" => &[clock_ns: number(&1) * 1.0e9]
    })
  end

  defp merge_values(product, report) do
    %{
      "epoch_count" => SP3.epoch_count(product),
      "satellites" => satellites(product),
      "single_source_count" => length(report.single_source),
      "quarantined_count" => length(report.quarantined),
      "position_outlier_count" => length(report.position_outliers),
      "clock_outlier_count" => length(report.clock_outliers)
    }
  end

  defp merge_sample(_product, nil), do: {:ok, %{}}

  defp merge_sample(product, {satellite, index}) do
    case SP3.state(product, satellite, index) do
      {:ok, state} -> {:ok, state(state)}
      {:error, reason} -> refusal(reason, %{}, @absent)
    end
  end

  defp broadcast_read(input, _options) do
    with {:ok, broadcast} <- navigation(input) do
      corrections = Broadcast.iono_corrections(broadcast)

      channels =
        for record <- Broadcast.glonass_records(broadcast), uniq: true do
          "R" <> slot = record.satellite_id
          %{"slot" => String.to_integer(slot), "channel" => record.freq_channel}
        end

      {:ok,
       %{
         "record_count" => Broadcast.record_count(broadcast),
         "glonass_record_count" => Broadcast.glonass_record_count(broadcast),
         "leap_seconds" => broadcast |> Broadcast.leap_seconds() |> whole(),
         "gps_klobuchar" => klobuchar(corrections.gps),
         "beidou_klobuchar" => klobuchar(corrections.beidou),
         "galileo_nequick" => bits(corrections.galileo),
         "glonass_channels" => Enum.sort_by(channels, & &1["slot"])
       }}
    end
  end

  defp whole(value) when is_float(value) and trunc(value) == value, do: trunc(value)
  defp whole(value), do: value

  defp klobuchar(nil), do: nil
  defp klobuchar(set), do: %{"alpha" => bits(set.alpha), "beta" => bits(set.beta)}

  defp broadcast_position(input, _options) do
    [satellite, time] = [input["satellite"], civil(input["time"], "GPST")]

    with {:ok, broadcast} <- navigation(input) do
      case Broadcast.position(broadcast, satellite, time) do
        {:ok, state} -> {:ok, state(state)}
        {:error, reason} -> refusal(reason, %{}, @absent)
      end
    end
  end

  defp clock_value(input, _options) do
    [satellite, time] = [input["satellite"], civil(input["time"], "GPST")]

    case Clock.parse(file(input["product"])) do
      {:ok, product} ->
        case Clock.clock_s(product, satellite, time) do
          {:ok, clock} -> {:ok, %{"clock_s" => bits(clock)}}
          {:error, reason} -> refusal(reason, %{}, @absent)
        end

      {:error, reason} ->
        {:error, "parse", nil, reason}
    end
  end

  defp pseudoranges(input, options) do
    index = input["epoch_index"]
    opts = options(options, %{"signals" => &[codes: members(&1, fn codes -> codes end)]})

    case Observations.parse(file(input["observations"])) do
      {:ok, observations} ->
        case Observations.pseudoranges(observations, index, opts) do
          {:ok, rows} ->
            {satellites, ranges} = Enum.unzip(rows)
            {:ok, %{"satellites" => satellites, "pseudoranges_m" => bits(ranges)}}

          {:error, reason} ->
            refusal(reason, %{codes: "signals"}, @absent)
        end

      {:error, reason} ->
        {:error, "parse", nil, reason}
    end
  end

  defp ionosphere_free(input, _options) do
    values = for name <- ~w(observation_1_m observation_2_m frequency_1_hz frequency_2_hz), do: number(input[name])

    case apply(IonosphereFree, :iono_free, values) do
      {:ok, combined} -> {:ok, %{"combined_m" => bits(combined)}}
      {:error, reason} -> refusal(reason)
    end
  end

  defp ionex_delay(input, options) do
    time = civil(input["time"], "UTC")

    call =
      case options["coverage"] do
        nil -> &Ionosphere.ionex_slant_delay(&1, &2, &3, &4, &5, time, &6)
        "strict" -> &evaluated_delay(&1, &2, &3, &4, &5, time, &6, Ionosphere.SlantPolicy.strict())
        "hold" -> &evaluated_delay(&1, &2, &3, &4, &5, time, &6, Ionosphere.SlantPolicy.hold())
      end

    case Ionosphere.parse_ionex(file(input["product"])) do
      {:ok, maps} ->
        delay(&call.(maps, &1, &2, &3, &4, &5), input)

      {:error, reason} ->
        {:error, "parse", nil, reason}
    end
  end

  defp evaluated_delay(maps, latitude, longitude, azimuth, elevation, time, frequency, policy) do
    with {:ok, evaluation} <-
           Ionosphere.ionex_slant_evaluation(maps, latitude, longitude, azimuth, elevation, time, frequency, policy),
         do: {:ok, evaluation.delay_m}
  end

  defp code_osb(input, options) do
    [satellite, observable, time] = [input["satellite"], input["observable"], civil(input["time"])]
    opts = options(options, %{"time_scale" => :time_scale})

    case Bias.parse_bias_sinex(file(input["product"])) do
      {:ok, set} ->
        bias(Bias.code_osb(set, satellite, observable, time, opts))

      {:error, reason} ->
        {:error, "parse", nil, reason}
    end
  end

  defp phase_osb(input, options) do
    [satellite, observable, time] = [input["satellite"], input["observable"], civil(input["time"])]
    carrier = if stated?(input, "carrier_hz"), do: [carrier_hz: number(input["carrier_hz"])], else: []
    opts = carrier ++ options(options, %{"time_scale" => :time_scale})

    case Bias.parse_bias_sinex(file(input["product"])) do
      {:ok, set} ->
        bias(Bias.phase_osb(set, satellite, observable, time, opts), "bias_cycles")

      {:error, reason} ->
        {:error, "parse", nil, reason}
    end
  end

  defp code_dcb(input, options) do
    # A member that the case leaves out is not stated here either.
    stated =
      for {name, key} <- [{"pair", :pair}, {"year", :year}, {"month", :month}], stated?(input, name) do
        {key, if(name == "pair", do: List.to_tuple(input[name]), else: input[name])}
      end

    [first, second] = input["observables"]
    [satellite, time] = [input["satellite"], civil(input["time"])]
    opts = options(options, %{"time_scale" => :time_scale})

    case Bias.parse_code_dcb(file(input["product"]), stated) do
      {:ok, set} ->
        found = Bias.code_dsb(set, satellite, first, second, time, opts)
        bias(found, "bias_s", %{"record_count" => length(Bias.records(set))})

      {:error, reason} when elem(reason, 0) in [:missing_field, :invalid_option, :invalid_input] ->
        refusal(reason)

      {:error, reason} ->
        {:error, "parse", nil, reason}
    end
  end

  defp bias(found, name \\ "bias_s", values \\ %{})
  defp bias({:ok, value, _records}, name, values), do: {:ok, Map.put(values, name, bits(value))}
  defp bias({:error, reason}, _name, _values), do: refusal(reason, %{unsupported_scale: "time_scale"}, @absent)

  defp klobuchar_delay(input, _options) do
    params = %{alpha: numbers(input["alpha"]), beta: numbers(input["beta"])}
    # The model reads the second of the day, which begins with that of the GPS week.
    epoch = NaiveDateTime.add(~N[1980-01-06 00:00:00.000000], round(number(input["gps_seconds"]) * 1.0e6), :microsecond)
    delay(&Ionosphere.klobuchar_delay(params, &1, &2, &3, &4, epoch, &5), input)
  end

  defp nequick_delay(input, _options) do
    [ai0, ai1, ai2] = numbers(input["coefficients"])
    scale = if stated?(input["time"], "scale"), do: [time_scale: input["time"]["scale"]], else: []

    call =
      &Ionosphere.galileo_nequick_g_delay(
        %{ai0: ai0, ai1: ai1, ai2: ai2},
        &1,
        &2,
        &3,
        &4,
        civil(input["time"]),
        &5,
        scale
      )

    delay(call, input)
  end

  defp delay(call, input) do
    [latitude, longitude, azimuth, elevation] =
      for name <- ~w(latitude_deg longitude_deg azimuth_deg elevation_deg), do: number(input[name])

    case call.(latitude, longitude, azimuth, elevation, number(input["frequency_hz"])) do
      {:ok, delay} -> {:ok, %{"delay_m" => bits(delay)}}
      {:error, reason} -> refusal(reason, %{time_scale: "scale"}, @absent)
    end
  end
end

defmodule Sidereon.Interface.Positioning do
  @moduledoc "The shared calls for positions, velocities and the integrity tests."

  import Sidereon.Interface.Case
  import Sidereon.Interface.Earth, only: [radians: 1]
  import Sidereon.Interface.Products, only: [navigation: 1]

  alias Sidereon.GNSS.Geometry
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.QC.RaimInput
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.StaticPositioning
  alias Sidereon.GNSS.Velocity

  @solution_options %{
    "ionosphere" => :ionosphere,
    "troposphere" => :troposphere,
    "weather" => &__MODULE__.weather/1,
    "troposphere_model" => &__MODULE__.troposphere_model/1,
    "robust" => &__MODULE__.robust/1,
    "initial_position_m" => &__MODULE__.initial_guess/1,
    "max_pdop" => :max_pdop,
    "max_gdop" => :max_gdop
  }

  @rinex_options Map.merge(@solution_options, %{
                   "satellites" => :satellites,
                   "galileo_ionosphere" => &__MODULE__.galileo_ionosphere/1
                 })

  @row_options Map.merge(@solution_options, %{
                 "klobuchar" => &__MODULE__.klobuchar/1,
                 "beidou_klobuchar" => &__MODULE__.beidou_klobuchar/1,
                 "galileo_nequick" => &__MODULE__.galileo_nequick/1,
                 "galileo_ionosphere" => &__MODULE__.galileo_ionosphere/1,
                 "glonass_channels" => &__MODULE__.glonass_channels/1
               })

  def calls do
    %{
      "spp.solve_rinex" => &solve_rinex/2,
      "spp.solve_assembled" => &solve_assembled/2,
      "spp.solve_rows" => &solve_rows/2,
      "static.solve" => &static/2,
      "dop.from_line_of_sight" => &dop/2,
      "fde.solve_rows" => &fde_rows/2,
      "velocity.solve_doppler" => &solve_doppler/2,
      "velocity.doppler_to_range_rate" => &doppler_to_range_rate/2,
      "raim.check" => &raim_check/2,
      "raim.chi2_inv" => &chi2_inv/2,
      "quality.check_solution" => &check_solution/2
    }
  end

  def weather(stated) do
    options(stated, %{
      "pressure_hpa" => :pressure_hpa,
      "temperature_k" => :temperature_k,
      "relative_humidity" => :relative_humidity
    })
  end

  def troposphere_model("saastamoinen_niell"), do: [troposphere_model: :saastamoinen_niell]
  def troposphere_model("rtklib"), do: [troposphere_model: :rtklib]
  def galileo_ionosphere("broadcast"), do: [galileo_ionosphere: :broadcast]
  def galileo_ionosphere("gps_klobuchar"), do: [galileo_ionosphere: :gps_klobuchar]
  def galileo_ionosphere("nequick_g"), do: [galileo_ionosphere: :nequick_g]

  def robust(stated) do
    [huber: true] ++
      options(stated, %{
        "huber_k" => :huber_k,
        "scale_floor_m" => :huber_sigma,
        "max_outer" => :huber_max_iter,
        "outer_tol_m" => :huber_outer_tol_m
      })
  end

  def initial_guess(position) do
    [x, y, z] = numbers(position)
    [initial_guess: {x, y, z, 0.0}]
  end

  def klobuchar(set), do: [klobuchar_alpha: numbers(set["alpha"]), klobuchar_beta: numbers(set["beta"])]

  def beidou_klobuchar(set), do: [beidou_klobuchar: %{alpha: numbers(set["alpha"]), beta: numbers(set["beta"])}]

  def galileo_nequick(coefficients), do: [galileo_nequick: coefficients |> numbers() |> List.to_tuple()]
  def glonass_channels(rows), do: [glonass_channels: Map.new(rows, &{&1["slot"], &1["channel"]})]

  defp files(input) do
    with {:ok, navigation} <- navigation(input) do
      case Observations.parse(file(input["observations"])) do
        {:ok, observations} -> {:ok, navigation, observations}
        {:error, reason} -> {:error, "parse", nil, reason}
      end
    end
  end

  defp at_epoch(rows, index) do
    case Enum.find(rows, &(&1.epoch_index == index)) do
      nil -> {:error, "not_found", nil, {:no_epoch, index}}
      row -> {:ok, row}
    end
  end

  defp solve_rinex(input, options) do
    [opts, index] = [options(options, @rinex_options), input["epoch_index"]]

    with {:ok, navigation, observations} <- files(input),
         {:ok, rows} <- SPP.solve_spp_from_rinex_obs(navigation, observations, opts),
         {:ok, row} <- at_epoch(rows, index),
         {:ok, solution} <- row.solution do
      {:ok, solution(solution)}
    else
      {:error, reason} -> solve_refusal(reason)
      refusal -> refusal
    end
  end

  # The limits of the solution belong to the solve, the others to the assembly.
  defp solve_assembled(input, options) do
    {limits, assembly} = options |> options(@rinex_options) |> Keyword.split([:max_pdop, :max_gdop])
    index = input["epoch_index"]

    with {:ok, navigation, observations} <- files(input),
         {:ok, rows} <- SPP.spp_inputs_from_rinex_obs(navigation, observations, assembly),
         {:ok, row} <- at_epoch(rows, index),
         {:ok, solution} <- Positioning.solve(navigation, row.observations, row.epoch, assembled(row) ++ limits) do
      {:ok, solution(solution)}
    else
      {:error, reason} -> solve_refusal(reason)
      refusal -> refusal
    end
  end

  defp assembled(row) do
    [
      initial_guess: row.initial_guess,
      ionosphere: row.corrections.ionosphere,
      troposphere: row.corrections.troposphere,
      klobuchar_alpha: row.klobuchar && row.klobuchar.alpha,
      klobuchar_beta: row.klobuchar && row.klobuchar.beta,
      beidou_klobuchar: row.beidou_klobuchar,
      galileo_nequick: row.galileo_nequick,
      sbas_iono_grid: row.sbas_iono_grid,
      glonass_channels: row.glonass_channels,
      qzss_clock: row.qzss_clock,
      troposphere_model: row.troposphere_model,
      galileo_ionosphere: row.galileo_ionosphere,
      pseudorange_code: row.pseudorange_code
    ] ++ Enum.to_list(row.met || %{}) ++ if(row.robust, do: [huber: true] ++ Enum.to_list(row.robust), else: [])
  end

  defp pseudoranges(input), do: Enum.map(input["observations"], &{&1["satellite"], number(&1["pseudorange_m"])})

  defp solve_rows(input, options) do
    [rows, time, opts] = [pseudoranges(input), civil(input["time"], "GPST"), options(options, @row_options)]

    with {:ok, navigation} <- navigation(input) do
      case Positioning.solve(navigation, rows, time, opts) do
        {:ok, solution} -> {:ok, solution(solution)}
        {:error, reason} -> solve_refusal(reason)
      end
    end
  end

  defp static(input, options) do
    position = &[initial_position: &1 |> numbers() |> List.to_tuple()]
    opts = options(options, Map.put(@row_options, "initial_position_m", position))
    epochs = Enum.map(input["epochs"], &{pseudoranges(&1), civil(&1["time"], "GPST")})

    with {:ok, navigation} <- navigation(input) do
      case StaticPositioning.solve(navigation, epochs, opts) do
        {:ok, solution} ->
          {:ok,
           %{
             "position_m" => bits([solution.position.x_m, solution.position.y_m, solution.position.z_m]),
             "clocks_s" => solution.per_epoch_clock |> Enum.sort_by(& &1.epoch_index) |> Enum.map(&bits(&1.clock_s)),
             "used_satellites" => solution.used_sats
           }}

        {:error, reason} ->
          solve_refusal(reason)
      end
    end
  end

  defp dop(input, _options) do
    rows = Enum.zip(Enum.map(input["lines_of_sight"], &List.to_tuple(numbers(&1))), numbers(input["weights"]))

    case Geometry.dop_with_convention(rows, radians(input["latitude_deg"]), radians(input["longitude_deg"])) do
      {:ok, dop} -> {:ok, Map.new(dop, fn {name, value} -> {to_string(name), bits(value)} end)}
      {:error, reason} -> refusal(reason, %{}, %{singular_geometry: "no_solution", too_few_satellites: "no_solution"})
    end
  end

  defp fde_rows(input, options) do
    names =
      Map.merge(@row_options, %{
        "p_fa" => :p_fa,
        "max_exclusions" => :max_exclusions,
        "max_exclusion_rms_m" => :max_exclusion_rms_m
      })

    [rows, time, opts] = [pseudoranges(input), civil(input["time"], "GPST"), options(options, names)]

    with {:ok, navigation} <- navigation(input) do
      case QC.fde(navigation, rows, time, opts) do
        {:ok, result} ->
          {:ok,
           result.solution
           |> solution()
           |> Map.merge(%{
             "excluded_satellites" => Enum.map(result.excluded, fn {satellite, _reason} -> satellite end),
             "fault_detected" => result.raim.fault_detected
           })}

        {:error, reason} ->
          solve_refusal(reason)
      end
    end
  end

  defp solution(solution) do
    %{
      "position_m" => bits([solution.position.x_m, solution.position.y_m, solution.position.z_m]),
      "clock_s" => bits(solution.rx_clock_s),
      "latitude_longitude_rad" => bits([solution.geodetic.lat_rad, solution.geodetic.lon_rad]),
      "height_m" => bits(solution.geodetic.height_m),
      "used_satellites" => solution.used_sats,
      "rejected_satellites" => Enum.map(solution.rejected_sats, fn {satellite, _reason} -> satellite end),
      "residuals_m" => bits(solution.residuals_m),
      "residual_rms_m" => bits(solution.residual_rms_m),
      "gdop" => bits(solution.dop && solution.dop.gdop),
      "pdop" => bits(solution.dop && solution.dop.pdop),
      "converged" => solution.metadata.converged,
      "ionosphere_models" =>
        Map.new(solution.metadata.ionosphere_models, fn {system, model} -> {system, to_string(model)} end),
      "ionosphere_applied" => solution.metadata.ionosphere_applied,
      "troposphere_applied" => solution.metadata.troposphere_applied,
      "redundancy" => solution.metadata.redundancy
    }
  end

  @no_solution [
    :too_few_satellites,
    :singular_geometry,
    :ephemeris_lost,
    :degenerate_geometry,
    :degenerate_geometry_gdop,
    :implausible_position,
    :no_convergence,
    :selection_unsettled,
    :fault_unresolved,
    :no_coarse_solution,
    :too_few_measurements
  ]

  defp solve_refusal(reason) do
    kinds = @no_solution |> Map.new(&{&1, "no_solution"}) |> Map.put(:ut1_outside_coverage, "unsupported")

    fields = %{
      duplicate_observation: "observations",
      empty_epochs: "epochs",
      missing_approx_position: "initial_position_m",
      missing_galileo_nequick_coefficients: "galileo_ionosphere",
      missing_klobuchar_coefficients: "klobuchar",
      missing_field: "klobuchar",
      huber_sigma: "scale_floor_m",
      huber_max_iter: "max_outer",
      huber_outer_tol_m: "outer_tol_m",
      initial_guess: "initial_position_m"
    }

    refusal(reason, fields, kinds)
  end

  defp solve_doppler(input, options) do
    rows = input["observations"]
    shifts = Enum.map(rows, &{&1["satellite"], number(&1["doppler_hz"])})
    [carriers, drifts] = for name <- ["carrier_hz", "satellite_clock_drift_s_s"], do: by_satellite(rows, name)

    opts =
      [observable: :doppler, carrier_hz_by_sat: carriers] ++
        if(drifts == %{}, do: [], else: [sat_clock_drift: drifts]) ++
        options(options, %{"light_time" => :light_time, "sagnac" => :sagnac})

    [time, receiver] = [civil(input["time"], "GPST"), input["receiver_position_m"] |> numbers() |> List.to_tuple()]

    with {:ok, navigation} <- navigation(input) do
      case Velocity.solve(navigation, shifts, time, receiver, opts) do
        {:ok, solved} ->
          {:ok,
           %{
             "velocity_m_s" => bits(vector(solved.velocity_m_s)),
             "speed_m_s" => bits(solved.speed_m_s),
             "clock_drift_s_s" => bits(solved.clock_drift_s_s),
             "used_satellites" => solved.used_sats,
             "residuals_m_s" => Enum.map(solved.used_sats, &bits(solved.residuals_m_s[&1]))
           }}

        {:error, reason} ->
          fields = %{
            no_observations: "observations",
            duplicate_observation: "observations",
            invalid_observation: "observations"
          }

          refusal(reason, fields, Map.new([:too_few_satellites, :singular_geometry], &{&1, "no_solution"}))
      end
    end
  end

  # The rows that state `name`, by satellite.
  defp by_satellite(rows, name),
    do: for(row <- rows, stated?(row, name), into: %{}, do: {row["satellite"], number(row[name])})

  defp vector(%{} = named), do: [named.x, named.y, named.z]
  defp vector(vector), do: vector

  defp doppler_to_range_rate(input, _options) do
    rate = Velocity.doppler_to_range_rate(number(input["doppler_hz"]), number(input["carrier_hz"]))
    if is_float(rate), do: {:ok, %{"range_rate_m_s" => bits(rate)}}, else: refusal(elem(rate, 1))
  end

  @quality_fields %{
    invalid_probability: "p_fa",
    invalid_residuals: "residuals_m",
    missing_variances: "variances_m2",
    invalid_variance: "variances_m2",
    invalid_weight: "weights",
    invalid_system_count: "system_count",
    invalid_dof: "degrees_of_freedom"
  }

  defp raim_check(input, options) do
    residuals = numbers(input["residuals_m"])
    variances = input["variances_m2"] && numbers(input["variances_m2"])

    opts =
      options(options, %{
        "p_fa" => :p_fa,
        "system_count" => :n_systems,
        "weights" => &[weights: Map.fetch!(%{"solution" => :solution, "unit" => :unit}, &1)],
        "satellite_weights" => &[weights: members(&1, fn weight -> number(weight) end)]
      })

    result = input["satellites"] |> RaimInput.new(residuals, variances) |> QC.raim(opts)

    {:ok,
     %{
       "fault_detected" => result.fault_detected,
       "test_statistic" => bits(result.test_statistic),
       "threshold" => bits(result.threshold),
       "degrees_of_freedom" => result.dof,
       "testable" => result.testable,
       "worst_satellite" => result.worst_sat
     }}
  rescue
    error in QC.QualityError -> refusal(error.kind, @quality_fields, %{singular_geometry: "no_solution"})
    # A probability that the function does not take at all, which its message names.
    error in ArgumentError -> {:error, "invalid_input", if(error.message =~ ":p_fa ", do: "p_fa"), error}
  end

  @limits [:degenerate_geometry, :degenerate_geometry_gdop, :implausible_position, :no_convergence]

  defp check_solution(input, options) do
    values =
      Map.merge(
        %{
          position_m: input["position_m"] |> numbers() |> List.to_tuple(),
          residuals_m: numbers(input["residuals_m"]),
          pdop: number(input["pdop"])
        },
        if(input["gdop"], do: %{single_clock_gdop: number(input["gdop"])}, else: %{})
      )

    opts = options(options, %{"max_pdop" => :max_pdop, "max_gdop" => :max_gdop})

    case QC.validate_solution(values, opts) do
      :ok -> {:ok, %{"accepted" => true}}
      {:error, reason} -> refusal(reason, %{}, Map.new(@limits, &{&1, "no_solution"}))
    end
  end

  defp chi2_inv(input, _options) do
    quantile = QC.chi2_inv(number(input["probability"]), input["degrees_of_freedom"])
    {:ok, %{"quantile" => bits(quantile)}}
  rescue
    error in QC.QualityError -> refusal(error.kind, %{@quality_fields | invalid_probability: "probability"})
    # A probability or a count that the function does not take at all.
    error in ArgumentError -> {:error, "invalid_input", nil, Exception.message(error)}
  end
end

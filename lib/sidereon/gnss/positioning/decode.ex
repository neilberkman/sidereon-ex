defmodule Sidereon.GNSS.Positioning.Decode do
  @moduledoc false

  alias Sidereon.GeometryQuality
  alias Sidereon.GNSS.Positioning.Solution

  def decode(
        {:ok, {position, rx_clock_s, geodetic, dop, residuals, used, rejected, metadata, system_clocks, system_tdops}}
      ) do
    decode(
      {:ok,
       {position, rx_clock_s, geodetic, dop, residuals, used, rejected, metadata, system_clocks, system_tdops, nil,
        {nil, nil}, nil, nil}}
    )
  end

  def decode(
        {:ok,
         {position, rx_clock_s, geodetic, dop, residuals, used, rejected, metadata, system_clocks, system_tdops,
          rx_clock_drift_s_s, position_covariance}}
      ) do
    decode(
      {:ok,
       {position, rx_clock_s, geodetic, dop, residuals, used, rejected, metadata, system_clocks, system_tdops,
        rx_clock_drift_s_s, position_covariance, nil, nil}}
    )
  end

  def decode(
        {:ok,
         {position, clock, geodetic, dop, residuals, used, rejected, metadata, clocks, tdops, drift, covariance,
          variances, weights}}
      ) do
    decode(
      {:ok,
       {position, clock, geodetic, dop, residuals, used, rejected, metadata, clocks, tdops, drift, covariance,
        variances, weights, nil}}
    )
  end

  def decode(
        {:ok,
         {position, rx_clock_s, geodetic, dop, residuals, used, rejected, metadata, system_clocks, system_tdops,
          rx_clock_drift_s_s, position_covariance, pseudorange_variances_m2, weights, single_clock_dop}}
      ) do
    decode(
      {:ok,
       {position, rx_clock_s, geodetic, dop, residuals, used, rejected, metadata, system_clocks, system_tdops,
        rx_clock_drift_s_s, position_covariance, pseudorange_variances_m2, weights, single_clock_dop, nil}}
    )
  end

  def decode(
        {:ok,
         {position, rx_clock_s, geodetic, dop, residuals, used, rejected, metadata, system_clocks, system_tdops,
          rx_clock_drift_s_s, position_covariance, pseudorange_variances_m2, weights, single_clock_dop,
          estpos_residuals}}
      ) do
    decode(
      {:ok,
       {position, rx_clock_s, geodetic, dop, residuals, used, rejected, metadata, system_clocks, system_tdops,
        rx_clock_drift_s_s, position_covariance, pseudorange_variances_m2, weights, single_clock_dop, estpos_residuals,
        []}}
    )
  end

  def decode(
        {:ok,
         {position, rx_clock_s, geodetic, dop, residuals, used, rejected, metadata, system_clocks, system_tdops,
          rx_clock_drift_s_s, position_covariance, pseudorange_variances_m2, weights, single_clock_dop,
          estpos_residuals, extrapolated}}
      ) do
    {:ok,
     %Solution{
       position: position_map(position),
       geodetic: geodetic_map(geodetic),
       rx_clock_s: rx_clock_s,
       rx_clock_drift_s_s: rx_clock_drift_s_s,
       system_clocks_s: Map.new(system_clocks),
       system_tdops: Map.new(system_tdops),
       position_covariance: covariance_map(position_covariance),
       dop: dop_map(dop),
       rtklib_single_clock_dop: dop_map(single_clock_dop),
       residuals_m: residuals,
       estpos_residuals: estpos_residuals,
       pseudorange_variances_m2: pseudorange_variances_m2,
       weights: weights,
       used_sats: used,
       extrapolated_sats: extrapolated,
       rejected_sats: Enum.map(rejected, fn {sat, reason} -> {sat, reason} end),
       metadata: metadata_map(metadata)
     }}
  end

  def decode(error), do: map_solve_error(error)

  def map_solve_error({:error, :too_few_satellites, used, required}),
    do: {:error, {:too_few_satellites, used, required}}

  def map_solve_error({:error, :singular_geometry}), do: {:error, :singular_geometry}

  def map_solve_error({:error, :duplicate_observation, sat}), do: {:error, {:duplicate_observation, sat}}

  def map_solve_error({:error, :ephemeris_lost, sat}), do: {:error, {:ephemeris_lost, sat}}

  def map_solve_error({:error, :ut1_outside_coverage, side}), do: {:error, {:ut1_outside_coverage, side}}

  def map_solve_error({:error, :selection_unsettled, passes}), do: {:error, {:selection_unsettled, passes}}

  def map_solve_error({:error, reason}), do: {:error, reason}

  def map_solve_error(other), do: {:error, other}

  defp position_map({x, y, z}), do: %{x_m: x, y_m: y, z_m: z}

  defp geodetic_map(nil), do: nil
  defp geodetic_map({lat, lon, h}), do: %{lat_rad: lat, lon_rad: lon, height_m: h}

  defp dop_map(nil), do: nil

  defp dop_map({gdop, pdop, hdop, vdop, tdop}), do: %{gdop: gdop, pdop: pdop, hdop: hdop, vdop: vdop, tdop: tdop}

  defp covariance_map({nil, nil}), do: %{ecef_m2: [], enu_m2: []}

  defp covariance_map({ecef_m2, enu_m2}), do: %{ecef_m2: ecef_m2, enu_m2: enu_m2}

  defp metadata_map(
         {iterations, converged, status, iono, tropo, outer_iterations, final_robust_scale_m, used_count, systems,
          redundancy, raim_checkable?, geometry_quality, ut1_degraded}
       ) do
    base = %{
      iterations: iterations,
      converged: converged,
      status: status,
      ionosphere_applied: iono,
      troposphere_applied: tropo,
      used_count: used_count,
      systems: systems,
      redundancy: redundancy,
      raim_checkable?: raim_checkable?,
      geometry_quality: GeometryQuality.from_nif(geometry_quality),
      ut1_degraded: ut1_degraded
    }

    case final_robust_scale_m do
      nil -> base
      scale -> Map.put(base, :huber, %{outer_iterations: outer_iterations, final_scale_m: scale})
    end
  end
end

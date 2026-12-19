defmodule Sidereon.Tolerances do
  @moduledoc """
  Shared named numerical tolerances of the GNSS and astrodynamics kernels.

  Every accessor reads its exact IEEE-754 binary64 value directly from the
  native engine (`sidereon_core::tolerances`).
  """

  alias Sidereon.NIF

  @type all_map :: %{
          pivot_epsilon: float(),
          frequency_match_eps_hz: float(),
          frequency_denominator_eps_hz: float(),
          whole_second_eps_s: float(),
          eccentricity_zero_eps: float(),
          vector_norm_zero_eps: float(),
          yaw_singularity_eps_rad: float(),
          glonass_time_eps_s: float(),
          doppler_grid_edge_eps_hz: float(),
          sbas_igp_coord_eps_deg: float(),
          ppp_frequency_rel_eps: float(),
          ppp_frequency_abs_eps_hz: float(),
          lambda_reduction_eps: float(),
          reduced_orbit_solver_tol: float(),
          reduced_orbit_kepler_step_eps_rad: float()
        }

  @doc "Return all named tolerances in a single map."
  @spec all() :: all_map()
  def all, do: NIF.tolerances_all()

  @doc "Pivot singularity epsilon (`PIVOT_EPSILON`)."
  @spec pivot_epsilon() :: float()
  def pivot_epsilon, do: all().pivot_epsilon

  @doc "Carrier frequency match tolerance in Hz (`FREQUENCY_MATCH_EPS_HZ`)."
  @spec frequency_match_eps_hz() :: float()
  def frequency_match_eps_hz, do: all().frequency_match_eps_hz

  @doc "Carrier combination frequency denominator threshold in Hz (`FREQUENCY_DENOMINATOR_EPS_HZ`)."
  @spec frequency_denominator_eps_hz() :: float()
  def frequency_denominator_eps_hz, do: all().frequency_denominator_eps_hz

  @doc "SP3 epoch instant comparison tolerance in seconds (`WHOLE_SECOND_EPS_S`)."
  @spec whole_second_eps_s() :: float()
  def whole_second_eps_s, do: all().whole_second_eps_s

  @doc "Circular-orbit eccentricity threshold (`ECCENTRICITY_ZERO_EPS`)."
  @spec eccentricity_zero_eps() :: float()
  def eccentricity_zero_eps, do: all().eccentricity_zero_eps

  @doc "Degenerate vector-norm threshold (`VECTOR_NORM_ZERO_EPS`)."
  @spec vector_norm_zero_eps() :: float()
  def vector_norm_zero_eps, do: all().vector_norm_zero_eps

  @doc "Satellite yaw singularity threshold in radians (`YAW_SINGULARITY_EPS_RAD`)."
  @spec yaw_singularity_eps_rad() :: float()
  def yaw_singularity_eps_rad, do: all().yaw_singularity_eps_rad

  @doc "GLONASS fixed-step residual-time loop tolerance in seconds (`GLONASS_TIME_EPS_S`)."
  @spec glonass_time_eps_s() :: float()
  def glonass_time_eps_s, do: all().glonass_time_eps_s

  @doc "Signal Doppler-grid endpoint tolerance in Hz (`DOPPLER_GRID_EDGE_EPS_HZ`)."
  @spec doppler_grid_edge_eps_hz() :: float()
  def doppler_grid_edge_eps_hz, do: all().doppler_grid_edge_eps_hz

  @doc "SBAS IGP coordinate equality tolerance in degrees (`SBAS_IGP_COORD_EPS_DEG`)."
  @spec sbas_igp_coord_eps_deg() :: float()
  def sbas_igp_coord_eps_deg, do: all().sbas_igp_coord_eps_deg

  @doc "Relative carrier-frequency tolerance for PPP code-bias checks (`PPP_FREQUENCY_REL_EPS`)."
  @spec ppp_frequency_rel_eps() :: float()
  def ppp_frequency_rel_eps, do: all().ppp_frequency_rel_eps

  @doc "Absolute carrier-frequency tolerance floor in Hz for PPP matching (`PPP_FREQUENCY_ABS_EPS_HZ`)."
  @spec ppp_frequency_abs_eps_hz() :: float()
  def ppp_frequency_abs_eps_hz, do: all().ppp_frequency_abs_eps_hz

  @doc "LAMBDA reduction permutation hysteresis (`LAMBDA_REDUCTION_EPS`)."
  @spec lambda_reduction_eps() :: float()
  def lambda_reduction_eps, do: all().lambda_reduction_eps

  @doc "Reduced-orbit trust-region solve convergence tolerance (`REDUCED_ORBIT_SOLVER_TOL`)."
  @spec reduced_orbit_solver_tol() :: float()
  def reduced_orbit_solver_tol, do: all().reduced_orbit_solver_tol

  @doc "Reduced-orbit Kepler Newton-step convergence threshold in radians (`REDUCED_ORBIT_KEPLER_STEP_EPS_RAD`)."
  @spec reduced_orbit_kepler_step_eps_rad() :: float()
  def reduced_orbit_kepler_step_eps_rad, do: all().reduced_orbit_kepler_step_eps_rad
end

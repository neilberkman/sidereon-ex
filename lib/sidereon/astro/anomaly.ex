defmodule Sidereon.Astro.Anomaly do
  @moduledoc """
  Kepler anomaly conversions and two-body propagation for classical elements.

  Every anomaly and propagated element is the exact solution for the given inputs,
  rounded once to the nearest double.

  Inputs outside the range that a function documents return
  `{:error, :invalid_input}`.
  """

  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.OrbitalElements

  @type scalar_result :: {:ok, float()} | {:error, atom() | Sidereon.argument_error()}
  @type kepler_solution :: %{anomaly: float(), iterations: non_neg_integer()}

  @doc """
  Mean anomaly to eccentric, parabolic (Barker) or hyperbolic anomaly.

  Input range: eccentricity in `[0, 1.0e6]`, elliptic mean anomaly up to `1.0e9`
  rad, and parabolic or hyperbolic mean anomaly up to `1.0e24` in magnitude.
  """
  @spec mean_to_eccentric(number(), number()) :: scalar_result()
  def mean_to_eccentric(mean_anom, ecc), do: scalar(:anomaly_mean_to_eccentric, mean_anom, ecc)

  @doc """
  Eccentric, parabolic (Barker) or hyperbolic anomaly to mean anomaly.

  Input range: eccentricity in `[0, 1.0e6]` and, in magnitude, eccentric anomaly
  up to `1.0e9` rad, parabolic (Barker) anomaly up to `1.0e12`, and hyperbolic
  anomaly up to `56`.
  """
  @spec eccentric_to_mean(number(), number()) :: scalar_result()
  def eccentric_to_mean(ecc_anom, ecc), do: scalar(:anomaly_eccentric_to_mean, ecc_anom, ecc)

  @doc """
  Eccentric, parabolic (Barker) or hyperbolic anomaly to true anomaly.

  Input range: eccentricity in `[0, 1.0e6]` and, in magnitude, eccentric anomaly
  up to `1.0e9` rad, parabolic (Barker) anomaly up to `1.0e12`, and hyperbolic
  anomaly up to `56`.
  """
  @spec eccentric_to_true(number(), number()) :: scalar_result()
  def eccentric_to_true(ecc_anom, ecc), do: scalar(:anomaly_eccentric_to_true, ecc_anom, ecc)

  @doc """
  True anomaly to eccentric, parabolic (Barker) or hyperbolic anomaly.

  Input range: eccentricity in `[0, 1.0e6]` and true anomaly up to `1.0e9` rad in
  magnitude. A parabolic or hyperbolic true anomaly must keep `1 + e cos(nu)` at
  `1.0e-9` or more, a radius of at most `1.0e9` times the semi-latus rectum, which
  excludes the asymptote. Whole turns may be added to it.
  """
  @spec true_to_eccentric(number(), number()) :: scalar_result()
  def true_to_eccentric(true_anom, ecc), do: scalar(:anomaly_true_to_eccentric, true_anom, ecc)

  @doc """
  Mean anomaly to true anomaly.

  Input range: eccentricity in `[0, 1.0e6]`, elliptic mean anomaly up to `1.0e9`
  rad, and parabolic or hyperbolic mean anomaly up to `1.0e24` in magnitude.
  """
  @spec mean_to_true(number(), number()) :: scalar_result()
  def mean_to_true(mean_anom, ecc), do: scalar(:anomaly_mean_to_true, mean_anom, ecc)

  @doc """
  True anomaly to mean anomaly.

  Input range: eccentricity in `[0, 1.0e6]` and true anomaly up to `1.0e9` rad in
  magnitude. A parabolic or hyperbolic true anomaly must keep `1 + e cos(nu)` at
  `1.0e-9` or more, a radius of at most `1.0e9` times the semi-latus rectum, which
  excludes the asymptote. Whole turns may be added to it.
  """
  @spec true_to_mean(number(), number()) :: scalar_result()
  def true_to_mean(true_anom, ecc), do: scalar(:anomaly_true_to_mean, true_anom, ecc)

  @doc """
  Solve Kepler's equation for the eccentric, parabolic (Barker) or hyperbolic
  anomaly. `iterations` counts the iterations to convergence and is zero for
  parabolic and circular orbits.

  Input range: eccentricity in `[0, 1.0e6]`, elliptic mean anomaly up to `1.0e9`
  rad, and parabolic or hyperbolic mean anomaly up to `1.0e24` in magnitude.
  """
  @spec solve_kepler(number(), number()) :: {:ok, kepler_solution()} | {:error, atom() | Sidereon.argument_error()}
  def solve_kepler(mean_anom, ecc) do
    case NIF.anomaly_solve_kepler(mean_anom / 1.0, ecc / 1.0) do
      {:ok, fields} -> {:ok, %{anomaly: fields.anomaly, iterations: fields.iterations}}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :anomaly_solve_kepler)
  end

  @doc """
  Propagate classical elements by `dt_s` under two-body Kepler motion.

  Input range: `p` in `[1.0e-9, 1.0e15]` km, semi-major axis of magnitude
  `[1.0e-21, 1.0e25]` km (not read for a parabolic orbit), `mu` in
  `[1.0e-9, 1.0e15]` km^3/s^2, `dt_s` zero or of magnitude `[1.0e-9, 1.0e15]` s,
  eccentricity in `[0, 1.0e6]`, inclination in `[0, pi]`, angles up to `1.0e9`
  rad, and an open-orbit true anomaly as `true_to_eccentric/2`. The mean anomaly
  swept by an ellipse
  must not exceed `1.0e9` rad, and that reached on an open orbit must not exceed
  `1.0e24`.
  """
  @spec propagate_kepler(OrbitalElements.t(), number(), number()) ::
          {:ok, OrbitalElements.t()} | {:error, term()}
  def propagate_kepler(%OrbitalElements{} = elements, dt_s, mu \\ OrbitalElements.mu_earth()) do
    case NIF.anomaly_propagate_kepler(classical_map(elements), mu / 1.0, dt_s / 1.0) do
      {:ok, fields} -> {:ok, to_classical(fields)}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :anomaly_propagate_kepler)
  end

  def mean_to_eccentric!(m, e), do: bang(mean_to_eccentric(m, e))
  def eccentric_to_mean!(a, e), do: bang(eccentric_to_mean(a, e))
  def eccentric_to_true!(a, e), do: bang(eccentric_to_true(a, e))
  def true_to_eccentric!(a, e), do: bang(true_to_eccentric(a, e))
  def mean_to_true!(m, e), do: bang(mean_to_true(m, e))
  def true_to_mean!(a, e), do: bang(true_to_mean(a, e))
  def solve_kepler!(m, e), do: bang(solve_kepler(m, e))

  def propagate_kepler!(elements, dt_s, mu \\ OrbitalElements.mu_earth()),
    do: bang(propagate_kepler(elements, dt_s, mu))

  defp scalar(fun, value, ecc) do
    apply(NIF, fun, [value / 1.0, ecc / 1.0])
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, fun)
  end

  defp classical_map(%OrbitalElements{} = elements) do
    elements
    |> Map.from_struct()
    |> Map.update!(:orbit_type, &Atom.to_string/1)
  end

  defp to_classical(fields) do
    %OrbitalElements{
      p: fields.p,
      a: fields.a,
      ecc: fields.ecc,
      incl: fields.incl,
      raan: fields.raan,
      argp: fields.argp,
      nu: fields.nu,
      arglat: fields.arglat,
      truelon: fields.truelon,
      lonper: fields.lonper,
      orbit_type: orbit_type_atom(fields.orbit_type)
    }
  end

  defp orbit_type_atom("elliptic"), do: :elliptic
  defp orbit_type_atom("circular"), do: :circular
  defp orbit_type_atom("parabolic"), do: :parabolic
  defp orbit_type_atom("hyperbolic"), do: :hyperbolic
  defp orbit_type_atom("elliptical_inclined"), do: :elliptical_inclined
  defp orbit_type_atom("elliptical_equatorial"), do: :elliptical_equatorial
  defp orbit_type_atom("circular_inclined"), do: :circular_inclined
  defp orbit_type_atom("circular_equatorial"), do: :circular_equatorial
  defp orbit_type_atom(other), do: other

  defp bang({:ok, value}), do: value
  defp bang({:error, reason}), do: raise(ArgumentError, "anomaly calculation failed: #{inspect(reason)}")
end

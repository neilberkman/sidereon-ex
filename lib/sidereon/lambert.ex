defmodule Sidereon.Lambert do
  @moduledoc """
  Lambert problem solver.

  Given two position vectors and a time of flight, find the velocities of the
  transfer orbit at both ends, with the time-of-flight equation of Lancaster and
  Blanchard, *A Unified Form of Lambert's Theorem* (1969), in the variables of
  Izzo, *Revisiting Lambert's Problem* (2015). The gravitational parameter is
  exactly `398600.4415` km^3/s^2.

  Every velocity component is the exact solution for the given inputs, rounded
  once to the nearest double. The choice between two solutions, and whether an
  orbit exists for a number of revolutions, are decided on exact values too.
  """

  @type vec3 :: {number(), number(), number()}
  @type error_reason ::
          :no_convergence
          | :zero_vector
          | :non_positive_time_of_flight
          | :degenerate_geometry
          | :non_finite_value
          | :energy_without_revolutions
  @type error :: {:error, {error_reason(), String.t()}}

  @doc """
  Solve Lambert's problem.

  ## Parameters

    * `r1`, `r2` - initial and final ECI position vectors in km
    * `v1` - initial velocity in km/s (needed for 180° transfers)
    * `dm` - direction of motion: `0` = short way, `1` = long way
    * `de` - direction of energy: `0` = low, `1` = high. It selects between the two
      orbits that exist with revolutions. With `nrev` 0 there is one orbit, and a
      `de` other than 0 gives `{:error, {:energy_without_revolutions, message}}`
    * `nrev` - number of revolutions (0, 1, 2, ...)
    * `dtsec` - time of flight in seconds

  ## Returns

  Returns `{v1t, v2t}` with the transfer velocity vectors at r1 and r2 in
  km/s, or `{:error, {reason, message}}` when no valid transfer exists.

  ## Input range

  `r1` and `r2` lengths in `[1.0e-9, 1.0e15]` km with a ratio of at most
  `1.0e9`, `dtsec` in `[1.0e-9, 1.0e15]` s, and `nrev >= 0`. Components below
  `1.0e-20` of the vector length count as zero. Directions count as the same if
  the sine of the angle between them is below `1.0e-15`: parallel positions are
  refused, and opposite positions take the transfer plane from `v1`. `v1` must be
  finite, and only a 180-degree transfer uses it: there its length must be zero or
  in `[1.0e-9, 1.0e9]` km/s.
  """
  @spec solve(vec3(), vec3(), vec3(), integer(), integer(), non_neg_integer(), number()) ::
          {{float(), float(), float()}, {float(), float(), float()}} | error()
  defdelegate solve(r1, r2, v1, dm, de, nrev, dtsec), to: Sidereon.NIF, as: :lambert_battin
end

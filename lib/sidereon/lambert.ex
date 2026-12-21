defmodule Sidereon.Lambert do
  @moduledoc """
  Lambert problem solver (Battin's method).

  Given two position vectors and time of flight, find the transfer orbit
  velocities using Battin's method (Battin 1987, *An Introduction to the
  Mathematics and Methods of Astrodynamics*). Evaluated from the published
  equations and compared with Orekit and high-precision arithmetic.
  """

  @type vec3 :: {number(), number(), number()}
  @type error_reason ::
          :no_convergence
          | :zero_vector
          | :non_positive_time_of_flight
          | :degenerate_geometry
          | :non_finite_value
  @type error :: {:error, {error_reason(), String.t()}}

  @doc """
  Solve Lambert's problem using Battin's method.

  ## Parameters

    * `r1`, `r2` - initial and final ECI position vectors in km
    * `v1` - initial velocity in km/s (needed for 180° transfers)
    * `dm` - direction of motion: `0` = short way, `1` = long way
    * `de` - direction of energy: `0` = low, `1` = high
    * `nrev` - number of revolutions (0, 1, 2, ...)
    * `dtsec` - time of flight in seconds

  ## Returns

  Returns `{v1t, v2t}` with the transfer velocity vectors at r1 and r2 in
  km/s, or `{:error, {reason, message}}` when no valid transfer exists.

  ## Input range

  `r1` and `r2` lengths in `[1.0e-9, 1.0e15]` km with a ratio of at most
  `1.0e9`, `dtsec` in `[1.0e-9, 1.0e15]` s, `v1` zero or of length
  `[1.0e-9, 1.0e9]` km/s, and `nrev >= 0`. Directions closer than `1.0e-15` rad
  count as the same: parallel endpoints are refused, and antipodal endpoints take
  the transfer plane from `v1`, which is read only then.
  """
  @spec solve(vec3(), vec3(), vec3(), integer(), integer(), non_neg_integer(), number()) ::
          {{float(), float(), float()}, {float(), float(), float()}} | error()
  defdelegate solve(r1, r2, v1, dm, de, nrev, dtsec), to: Sidereon.NIF, as: :lambert_battin
end

defmodule Sidereon.Forces.SolidEarthPoleTideGravity do
  @moduledoc """
  The gravity of the solid Earth pole tide with stated constants.

  The motion of the pole changes the centrifugal potential, and the deformation that
  follows the coefficients of degree two and order one (IERS Conventions 2010, section
  6.4). The struct is a force model for `Sidereon.Forces` and for `:additional_forces` of
  a propagation, where it needs a body-fixed frame provider with polar motion.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.Coordinates
  alias Sidereon.Forces
  alias Sidereon.Forces.SphericalHarmonicGravity.SphericalHarmonicCoefficient
  alias Sidereon.NIF
  alias Sidereon.Validation.Numbers

  @enforce_keys [:mu_earth_km3_s2, :reference_radius_km]
  defstruct @enforce_keys

  @type t :: %__MODULE__{mu_earth_km3_s2: number(), reference_radius_km: number()}

  @doc "Return the tide with the constants of the built-in `:solid_earth_pole_tide`."
  @spec default() :: t()
  def default do
    {mu, radius} = NIF.solid_earth_pole_tide_defaults()
    %__MODULE__{mu_earth_km3_s2: mu, reference_radius_km: radius}
  end

  @doc """
  Return the correction of the normalized coefficients of degree two and order one.

  `time` is an instant as `Sidereon.Coordinates` takes it, and `polar_motion` the
  coordinates `{xp_rad, yp_rad}` of the pole. `:validity` is the policy for an instant
  outside the UT1 table.
  """
  @spec coefficient_correction(t(), term(), {number(), number()}, keyword()) ::
          {:ok, SphericalHarmonicCoefficient.t()} | {:error, term()}
  @option_keys [:validity]
  def coefficient_correction(%__MODULE__{} = tide, time, polar_motion, opts \\ []) do
    with {:ok, {:solid_earth_pole_tide, mu, radius}} <- native(tide),
         {:ok, pole} <- Numbers.finite_pair(polar_motion, on_error: fn _ -> {:invalid_input, :polar_motion} end),
         {:ok, scales, _pole, _validity} <- Coordinates.frame_inputs(time, opts),
         {:ok, fields} <- NIF.solid_earth_pole_tide_correction(mu, radius, scales, pole) do
      {:ok, struct!(SphericalHarmonicCoefficient, fields)}
    end
    |> Forces.decode()
  end

  @doc false
  @spec native(t()) :: {:ok, tuple()} | {:error, term()}
  def native(%__MODULE__{} = tide) do
    with {:ok, mu} <-
           Numbers.finite_float(tide.mu_earth_km3_s2, on_error: fn _ -> {:invalid_input, :mu_earth_km3_s2} end),
         {:ok, radius} <-
           Numbers.finite_float(tide.reference_radius_km, on_error: fn _ -> {:invalid_input, :reference_radius_km} end),
         do: {:ok, {:solid_earth_pole_tide, mu, radius}}
  end
end

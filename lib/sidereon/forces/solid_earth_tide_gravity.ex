defmodule Sidereon.Forces.SolidEarthTideGravity do
  @moduledoc """
  The gravity of the solid Earth tide with stated constants.

  The Sun and the Moon deform the Earth, which changes the gravity coefficients of
  degrees two to four (IERS Conventions 2010, section 6.2). The struct is a force model
  for `Sidereon.Forces` and for `:additional_forces` of a propagation, where it needs a
  body-fixed frame provider. `:frequency_dependent` includes the second step of the
  conventions. `:tide_system` is the permanent-tide convention of the gravity field that
  the tide is added to: a `:zero_tide` field already contains the permanent deformation.
  """

  alias Sidereon.Forces
  alias Sidereon.Forces.PropagationError
  alias Sidereon.Forces.SphericalHarmonicGravity
  alias Sidereon.Forces.SphericalHarmonicGravity.SphericalHarmonicCoefficient
  alias Sidereon.NIF
  alias Sidereon.Propagator.Analytic
  alias Sidereon.Propagator.PropagationContext
  alias Sidereon.Validation.Numbers

  @constants [:mu_earth_km3_s2, :reference_radius_km, :gm_sun_km3_s2, :gm_moon_km3_s2]
  @enforce_keys @constants ++ [:frequency_dependent, :tide_system]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          mu_earth_km3_s2: number(),
          reference_radius_km: number(),
          gm_sun_km3_s2: number(),
          gm_moon_km3_s2: number(),
          frequency_dependent: boolean(),
          tide_system: :tide_free | :zero_tide | :mean_tide
        }

  @doc "Return the tide with the constants of the built-in `:solid_earth_tide`."
  @spec default() :: t()
  def default, do: struct!(__MODULE__, NIF.solid_earth_tide_defaults(nil))

  @doc "Return the tide with the gravitational parameter, radius and tide system of a gravity model."
  @spec for_geopotential(SphericalHarmonicGravity.t()) :: t()
  def for_geopotential(%SphericalHarmonicGravity{handle: handle}),
    do: struct!(__MODULE__, NIF.solid_earth_tide_defaults(handle))

  @doc """
  Return the corrections of the normalized coefficients at a TDB epoch in seconds since J2000.

  The positions of the Sun and the Moon and the rotation of the Earth come from `context`,
  which needs a body-fixed frame provider.
  """
  @spec coefficient_corrections_at_epoch(t(), number(), PropagationContext.t()) ::
          {:ok, [SphericalHarmonicCoefficient.t()]} | {:error, PropagationError.t()}
  def coefficient_corrections_at_epoch(%__MODULE__{} = tide, epoch_tdb_seconds, %PropagationContext{handle: context}) do
    with {:ok, tide} <- checked(tide),
         {:ok, epoch} <-
           Numbers.finite_float(epoch_tdb_seconds, on_error: fn _ -> {:invalid_input, :epoch_tdb_seconds} end) do
      NIF.solid_earth_tide_corrections_at_epoch(tide, epoch, context)
    end
    |> coefficients()
  end

  @doc "Return the corrections of the normalized coefficients for ITRF positions of the Sun and the Moon in km."
  @spec coefficient_corrections_for_bodies(t(), Analytic.vector(), Analytic.vector()) ::
          {:ok, [SphericalHarmonicCoefficient.t()]} | {:error, PropagationError.t()}
  def coefficient_corrections_for_bodies(%__MODULE__{} = tide, sun_itrf_km, moon_itrf_km) do
    with {:ok, tide} <- checked(tide),
         {:ok, sun} <- Numbers.finite_vec3(sun_itrf_km, on_error: fn _ -> {:invalid_input, :sun_itrf_km} end),
         {:ok, moon} <- Numbers.finite_vec3(moon_itrf_km, on_error: fn _ -> {:invalid_input, :moon_itrf_km} end) do
      NIF.solid_earth_tide_corrections_for_bodies(tide, sun, moon)
    end
    |> coefficients()
  end

  @doc false
  @spec native(t()) :: {:ok, tuple()} | {:error, term()}
  def native(%__MODULE__{} = tide) do
    with {:ok, tide} <- checked(tide), do: {:ok, {:solid_earth_tide, tide}}
  end

  defp coefficients(result) do
    with {:ok, rows} <- Forces.decode(result),
         do: {:ok, Enum.map(rows, &struct!(SphericalHarmonicCoefficient, &1))}
  end

  defp checked(tide) do
    with {:ok, tide} <- Enum.reduce_while(@constants, {:ok, tide}, &constant/2) do
      cond do
        not is_boolean(tide.frequency_dependent) -> {:error, {:invalid_input, :frequency_dependent}}
        tide.tide_system not in [:tide_free, :zero_tide, :mean_tide] -> {:error, {:invalid_input, :tide_system}}
        true -> {:ok, tide}
      end
    end
  end

  defp constant(key, {:ok, tide}) do
    case Numbers.finite_float(Map.fetch!(tide, key), on_error: fn _ -> {:invalid_input, key} end) do
      {:ok, value} -> {:cont, {:ok, Map.replace!(tide, key, value)}}
      error -> {:halt, error}
    end
  end
end

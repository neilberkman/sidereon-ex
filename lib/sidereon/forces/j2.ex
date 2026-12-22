defmodule Sidereon.Forces.J2 do
  @moduledoc """
  Earth's oblateness (J2) perturbation force model.
  """

  alias Sidereon.NIF

  @doc """
  Compute the acceleration due to the second-degree zonal harmonic (J2)
  geopotential perturbation in ECI.

  Raises `ArgumentError` where the acceleration is not a finite double, at the
  geocenter for example.
  """
  @spec acceleration({float(), float(), float()}, {float(), float(), float()}) ::
          {float(), float(), float()}
  def acceleration({_x, _y, _z} = position, {_vx, _vy, _vz} = velocity),
    do: NIF.force_j2_acceleration(position, velocity)
end

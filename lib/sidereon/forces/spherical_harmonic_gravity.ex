defmodule Sidereon.Forces.SphericalHarmonicGravity do
  @moduledoc """
  Fully normalized spherical-harmonic perturbing gravity. Body-fixed evaluation
  uses Holmes–Featherstone recursion. The perturbation begins at degree two.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.Forces
  alias Sidereon.Forces.IcgemGravityField
  alias Sidereon.Forces.PropagationError
  alias Sidereon.NIF
  alias Sidereon.Propagator.Analytic
  alias Sidereon.Validation.Numbers

  @enforce_keys [:handle]
  defstruct [:handle]
  @opaque t :: %__MODULE__{handle: reference()}

  @field_keys [:mu_km3_s2, :reference_radius_km, :degree, :order, :tide_system]

  defmodule SphericalHarmonicCoefficient do
    @moduledoc "Fully normalized cosine and sine coefficients at a degree and order. This struct compares by value."
    @enforce_keys [:degree, :order, :c, :s]
    defstruct [:degree, :order, :c, :s]
    @type t :: %__MODULE__{degree: non_neg_integer(), order: non_neg_integer(), c: float(), s: float()}
  end

  @doc "Construct a truncated gravity model from EGM96 coefficients with the constants of EGM96."
  @spec egm96_truncated(non_neg_integer(), non_neg_integer()) :: {:ok, t()} | {:error, PropagationError.t()}
  def egm96_truncated(degree, order) do
    with {:ok, degree, order} <- truncation(degree, order),
         do: model(NIF.harmonic_gravity_egm96_truncated(degree, order))
  end

  @doc """
  Construct a truncated EGM96 model with the gravitational parameter of the built-in propagation.

  `egm96_truncated/2` keeps the constants of EGM96 itself.
  """
  @spec earth_egm96_truncated(non_neg_integer(), non_neg_integer()) :: {:ok, t()} | {:error, PropagationError.t()}
  def earth_egm96_truncated(degree, order) do
    with {:ok, degree, order} <- truncation(degree, order),
         do: model(NIF.harmonic_gravity_earth_egm96_truncated(degree, order))
  end

  @typedoc """
  What a coefficient set needs beside its values, none of which has a default:
  `:mu_km3_s2`, `:reference_radius_km`, the largest `:degree` and `:order` to evaluate
  and the permanent-tide convention `:tide_system`.
  """
  @type field :: [
          mu_km3_s2: number(),
          reference_radius_km: number(),
          degree: non_neg_integer(),
          order: non_neg_integer(),
          tide_system: IcgemGravityField.tide_system()
        ]

  @doc """
  Construct a gravity model from fully normalized coefficients.

  `coefficients` are `SphericalHarmonicCoefficient` structs. A degree and order that they
  leave out counts as zero.
  """
  @spec from_normalized_coefficients([SphericalHarmonicCoefficient.t()], field()) ::
          {:ok, t()} | {:error, PropagationError.t()}
  @option_keys {@field_keys, error: :option_error}
  def from_normalized_coefficients(coefficients, field) when is_list(coefficients) do
    with {:ok, constants} <- constants(field),
         {:ok, rows} <- coefficient_rows(coefficients),
         do: model(NIF.harmonic_gravity_from_coefficients(constants, rows))
  end

  @doc """
  Construct a gravity model from a text table with `degree order C S` in every row.

  The coefficients are fully normalized. The field is stated as in
  `from_normalized_coefficients/2`.
  """
  @spec from_normalized_ascii_table(String.t(), field()) :: {:ok, t()} | {:error, PropagationError.t()}
  @option_keys {@field_keys, error: :option_error}
  def from_normalized_ascii_table(table, field) when is_binary(table) do
    with {:ok, constants} <- constants(field),
         do: model(NIF.harmonic_gravity_from_table(constants, table))
  end

  defp model(result) do
    with {:ok, handle} <- Forces.decode(result), do: {:ok, %__MODULE__{handle: handle}}
  end

  defp truncation(degree, order) do
    with {:ok, degree} <- index(degree, :degree), {:ok, order} <- index(order, :order), do: {:ok, degree, order}
  end

  defp index(value, field) do
    value |> Numbers.integer(:u16, on_error: fn _ -> {:invalid_input, field} end) |> Forces.decode()
  end

  defp constants(field) do
    with {:ok, mu} <- number(field, :mu_km3_s2),
         {:ok, radius} <- number(field, :reference_radius_km),
         {:ok, degree} <- stated(field, :degree),
         {:ok, order} <- stated(field, :order),
         {:ok, tide} <- stated(field, :tide_system),
         {:ok, degree, order} <- truncation(degree, order) do
      if tide in [:tide_free, :zero_tide, :mean_tide],
        do: {:ok, {mu, radius, degree, order, tide}},
        else: Forces.decode({:error, {:invalid_input, :tide_system}})
    end
  end

  defp number(field, key) do
    with {:ok, value} <- stated(field, key) do
      value |> Numbers.finite_float(on_error: fn _ -> {:invalid_input, key} end) |> Forces.decode()
    end
  end

  defp stated(field, key) do
    case field[key] do
      nil -> Forces.decode({:error, {:missing_field, key}})
      value -> {:ok, value}
    end
  end

  defp coefficient_rows(coefficients) do
    coefficients
    |> Enum.reduce_while({:ok, []}, fn coefficient, {:ok, rows} ->
      case coefficient_row(coefficient) do
        {:ok, row} -> {:cont, {:ok, [row | rows]}}
        error -> {:halt, error}
      end
    end)
    |> then(fn result -> with {:ok, rows} <- result, do: {:ok, Enum.reverse(rows)} end)
  end

  defp coefficient_row(%SphericalHarmonicCoefficient{} = coefficient) do
    refused = [on_error: fn _ -> {:invalid_input, {:coefficient, coefficient}} end]

    with {:ok, degree} <- Numbers.integer(coefficient.degree, :u16, refused),
         {:ok, order} <- Numbers.integer(coefficient.order, :u16, refused),
         {:ok, c} <- Numbers.finite_float(coefficient.c, refused),
         {:ok, s} <- Numbers.finite_float(coefficient.s, refused) do
      {:ok, {degree, order, c, s}}
    else
      error -> Forces.decode(error)
    end
  end

  defp coefficient_row(other), do: Forces.decode({:error, {:invalid_input, {:coefficient, other}}})

  defp option_error(reason), do: Forces.option_error(reason)

  @doc "Compare spherical-harmonic gravity models by value."
  @spec equal?(t(), t()) :: boolean()
  def equal?(%__MODULE__{handle: first}, %__MODULE__{handle: second}), do: NIF.harmonic_gravity_equal(first, second)

  @doc "Return the fully normalized coefficient at TT seconds past J2000, if stored."
  @spec coefficient_at(t(), non_neg_integer(), non_neg_integer(), number()) ::
          {:ok, SphericalHarmonicCoefficient.t() | nil} | {:error, PropagationError.t()}
  def coefficient_at(%__MODULE__{handle: handle}, degree, order, epoch) do
    case Forces.decode(NIF.harmonic_gravity_coefficient_at(handle, degree, order, epoch / 1.0)) do
      {:ok, nil} -> {:ok, nil}
      {:ok, value} -> {:ok, struct!(SphericalHarmonicCoefficient, value)}
      {:error, _error} = error -> error
    end
  end

  @doc "Return the perturbing potential of a static field in km²/s²."
  @spec body_fixed_potential_km2_s2(t(), Analytic.vector()) :: {:ok, float()} | {:error, PropagationError.t()}
  def body_fixed_potential_km2_s2(%__MODULE__{handle: handle}, position) do
    Forces.decode(NIF.harmonic_gravity_body_fixed_potential_km2_s2(handle, Analytic.native_vector(position)))
  end

  @doc "Return the perturbing potential in km²/s² at TT seconds past J2000."
  @spec body_fixed_potential_at_km2_s2(t(), Analytic.vector(), number()) ::
          {:ok, float()} | {:error, PropagationError.t()}
  def body_fixed_potential_at_km2_s2(%__MODULE__{handle: handle}, position, epoch) do
    Forces.decode(
      NIF.harmonic_gravity_body_fixed_potential_at_km2_s2(handle, Analytic.native_vector(position), epoch / 1.0)
    )
  end

  @doc "Return the perturbing acceleration of a static field in km/s²."
  @spec body_fixed_acceleration_km_s2(t(), Analytic.vector()) ::
          {:ok, Analytic.vector()} | {:error, PropagationError.t()}
  def body_fixed_acceleration_km_s2(%__MODULE__{handle: handle}, position) do
    Forces.decode(NIF.harmonic_gravity_body_fixed_acceleration_km_s2(handle, Analytic.native_vector(position)))
  end

  @doc "Return the perturbing acceleration in km/s² at TT seconds past J2000."
  @spec body_fixed_acceleration_at_km_s2(t(), Analytic.vector(), number()) ::
          {:ok, Analytic.vector()} | {:error, PropagationError.t()}
  def body_fixed_acceleration_at_km_s2(%__MODULE__{handle: handle}, position, epoch) do
    Forces.decode(
      NIF.harmonic_gravity_body_fixed_acceleration_at_km_s2(handle, Analytic.native_vector(position), epoch / 1.0)
    )
  end

  @doc "Return `{potential_m2_s2, acceleration_m_s2}` from a body-fixed position in metres at TT seconds past J2000."
  @spec body_fixed_perturbation_at_si(t(), Analytic.vector(), number()) ::
          {:ok, {float(), Analytic.vector()}} | {:error, PropagationError.t()}
  def body_fixed_perturbation_at_si(%__MODULE__{handle: handle}, position_m, epoch_tt_j2000_s) do
    Forces.decode(
      NIF.harmonic_gravity_body_fixed_perturbation_at_si(
        handle,
        Analytic.native_vector(position_m),
        epoch_tt_j2000_s / 1.0
      )
    )
  end

  @doc "Return the gravitational parameter in km³/s²."
  @spec mu_km3_s2(t()) :: float()
  def mu_km3_s2(%__MODULE__{handle: handle}), do: NIF.harmonic_gravity_mu_km3_s2(handle)

  @doc "Return the reference radius in km."
  @spec reference_radius_km(t()) :: float()
  def reference_radius_km(%__MODULE__{handle: handle}), do: NIF.harmonic_gravity_reference_radius_km(handle)

  @doc "Return the maximum evaluation degree."
  @spec max_degree(t()) :: non_neg_integer()
  def max_degree(%__MODULE__{handle: handle}), do: NIF.harmonic_gravity_max_degree(handle)

  @doc "Return the maximum evaluation order."
  @spec max_order(t()) :: non_neg_integer()
  def max_order(%__MODULE__{handle: handle}), do: NIF.harmonic_gravity_max_order(handle)

  @doc "Return the permanent-tide convention."
  @spec tide_system(t()) :: IcgemGravityField.tide_system()
  def tide_system(%__MODULE__{handle: handle}), do: NIF.harmonic_gravity_tide_system(handle)

  @doc "Return whether the gravity model evaluates time-variable terms."
  @spec time_variable?(t()) :: boolean()
  def time_variable?(%__MODULE__{handle: handle}), do: NIF.harmonic_gravity_is_time_variable(handle)
end

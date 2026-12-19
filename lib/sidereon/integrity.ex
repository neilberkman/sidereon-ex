defmodule Sidereon.Integrity do
  @moduledoc """
  Shared covariance-ellipse, row gain metric, and normal-tail special-function
  primitives (`sidereon_core::integrity`).
  """

  alias Sidereon.NIF

  @type maybe_non_finite :: number() | :infinity | :neg_infinity | :nan

  defmodule ErrorEllipse2 do
    @moduledoc "Confidence ellipse computed from a symmetric 2x2 covariance block."
    @enforce_keys [:confidence, :chi_square_scale, :semi_major, :semi_minor, :orientation_rad]
    defstruct [:confidence, :chi_square_scale, :semi_major, :semi_minor, :orientation_rad]

    @type t :: %__MODULE__{
            confidence: float(),
            chi_square_scale: float(),
            semi_major: float(),
            semi_minor: float(),
            orientation_rad: float()
          }
  end

  defmodule IntegrityError do
    @moduledoc "Typed error returned by `Sidereon.Integrity` primitives."
    alias Sidereon.Integrity.IntegrityError

    defstruct [:kind, :detail, :message]

    @type kind :: :non_finite | :not_positive_semidefinite | :invalid_probability | :invalid_input | :singular
    @type t :: %__MODULE__{kind: kind(), detail: map(), message: String.t()}

    defimpl String.Chars do
      def to_string(%IntegrityError{message: message}), do: message
    end
  end

  @doc "Confidence ellipse for a symmetric 2x2 covariance block at `confidence` in `[0, 1)`."
  @spec error_ellipse_2x2([[maybe_non_finite()]], maybe_non_finite()) ::
          {:ok, ErrorEllipse2.t()} | {:error, IntegrityError.t()}
  def error_ellipse_2x2(covariance, confidence) when is_list(covariance) do
    case NIF.integrity_error_ellipse_2x2(covariance, confidence) do
      {:ok, map} -> {:ok, struct!(ErrorEllipse2, map)}
      {:error, %{} = details} -> {:error, struct!(IntegrityError, details)}
    end
  end

  @doc "One-sigma (unit chi-square scale) ellipse for a symmetric 2x2 covariance block."
  @spec error_ellipse_2x2_unit([[maybe_non_finite()]]) :: {:ok, ErrorEllipse2.t()} | {:error, IntegrityError.t()}
  def error_ellipse_2x2_unit(covariance) when is_list(covariance) do
    case NIF.integrity_error_ellipse_2x2_unit(covariance) do
      {:ok, map} -> {:ok, struct!(ErrorEllipse2, map)}
      {:error, %{} = details} -> {:error, struct!(IntegrityError, details)}
    end
  end

  @doc "Standard deviation `sqrt(sum_i (g_i * sigma_i)^2)` for one gain row and per-measurement sigmas."
  @spec metric_sigma([maybe_non_finite()], [maybe_non_finite()]) :: maybe_non_finite()
  def metric_sigma(gain_row, sigmas_m) when is_list(gain_row) and is_list(sigmas_m) do
    NIF.integrity_metric_sigma(to_nif_floats(gain_row), to_nif_floats(sigmas_m))
  end

  @doc "Covariance cross term `sum_i (g_a_i * g_b_i * sigma_i^2)` for two gain rows and per-measurement sigmas."
  @spec metric_cross([maybe_non_finite()], [maybe_non_finite()], [maybe_non_finite()]) :: maybe_non_finite()
  def metric_cross(gain_row_a, gain_row_b, sigmas_m)
      when is_list(gain_row_a) and is_list(gain_row_b) and is_list(sigmas_m) do
    NIF.integrity_metric_cross(to_nif_floats(gain_row_a), to_nif_floats(gain_row_b), to_nif_floats(sigmas_m))
  end

  @doc "Inverse complementary error function `erfc_inv(y)` for `y` in `(0, 2)`, or `nil` outside domain."
  @spec erfc_inv(maybe_non_finite()) :: float() | nil
  def erfc_inv(y), do: NIF.integrity_erfc_inv(encode_maybe_non_finite!(y))

  @doc "Upper standard-normal tail probability `Q(x) = 1 - Phi(x)`."
  @spec normal_q(maybe_non_finite()) :: maybe_non_finite()
  def normal_q(x), do: NIF.integrity_normal_q(encode_maybe_non_finite!(x))

  @doc "Inverse upper standard-normal tail probability `Q^-1(p)` for `p` in `(0, 1)`, or `nil` outside domain."
  @spec normal_q_inv(maybe_non_finite()) :: float() | nil
  def normal_q_inv(p), do: NIF.integrity_normal_q_inv(encode_maybe_non_finite!(p))

  defp encode_maybe_non_finite!(v) when is_number(v), do: v / 1.0
  defp encode_maybe_non_finite!(v) when v in [:infinity, :neg_infinity, :nan], do: v

  defp encode_maybe_non_finite!(v) do
    raise ArgumentError, "expected a finite number or :infinity, :neg_infinity, or :nan, got: #{inspect(v)}"
  end

  defp to_nif_floats(values) do
    Enum.map(values, &encode_maybe_non_finite!/1)
  end
end

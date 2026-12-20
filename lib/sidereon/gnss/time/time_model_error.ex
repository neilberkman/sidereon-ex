defmodule Sidereon.GNSS.Time.TimeModelError do
  @moduledoc """
  Structured error returned by split time-coordinate constructors and
  conversions (`Sidereon.GNSS.Time.GpsCoord`).
  """

  @enforce_keys [:field, :reason, :message]
  defstruct [:field, :reason, :message]

  @type t :: %__MODULE__{
          field: String.t(),
          reason: String.t(),
          message: String.t()
        }

  @doc false
  @spec from_nif_map(map()) :: t()
  def from_nif_map(%{field: field, reason: reason, message: message}) do
    %__MODULE__{field: field, reason: reason, message: message}
  end

  @doc false
  @spec invalid(String.t(), String.t()) :: t()
  def invalid(field, reason) do
    %__MODULE__{
      field: field,
      reason: reason,
      message: "invalid time model input #{field}: #{reason}"
    }
  end
end

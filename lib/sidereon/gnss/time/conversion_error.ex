defmodule Sidereon.GNSS.Time.ConversionError do
  @moduledoc """
  A refusal of a time conversion.

  `kind` is `:not_finite`, `:out_of_range`, `:invalid_leap_second`,
  `:before_leap_second_table`, `:unsupported_scale`, `:not_whole_unit` or `:invalid_input`.
  `field` names the input, `scale` the time scale where the refusal depends on one, and
  `reason` says what is wrong where the kind does not.
  """

  @enforce_keys [:kind, :field, :message]
  defstruct [:kind, :field, :scale, :reason, :message]

  @type kind ::
          :not_finite
          | :out_of_range
          | :invalid_leap_second
          | :before_leap_second_table
          | :unsupported_scale
          | :not_whole_unit
          | :invalid_input

  @type t :: %__MODULE__{
          kind: kind(),
          field: String.t(),
          scale: String.t() | nil,
          reason: String.t() | nil,
          message: String.t()
        }

  defimpl String.Chars do
    def to_string(error), do: error.message
  end
end

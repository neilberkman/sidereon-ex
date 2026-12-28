defmodule Sidereon.GNSS.Bias.Header do
  @moduledoc """
  The header of a bias product, as `Sidereon.GNSS.Bias.header/1` gives it.

    * `:sinex` - the first line of a Bias-SINEX file, a
      `Sidereon.GNSS.Bias.SinexHeader`, or `nil` for a CODE DCB product without one.
    * `:file_reference`, `:description` - the rows of the blocks `FILE/REFERENCE` and
      `BIAS/DESCRIPTION` in the order of the file, each `%{keyword: keyword, value: value,
      line: line}`. A keyword may be in several rows.
    * `:dcb_meta` - the pair, the month, the time scale and the system of the receivers of a
      CODE DCB product, as the options of `Sidereon.GNSS.Bias.load_code_dcb/2` and
      `Sidereon.GNSS.Bias.set_dcb_meta/2`, or `nil`.
  """

  alias Sidereon.GNSS.Bias.SinexHeader

  @enforce_keys [:sinex, :file_reference, :description, :dcb_meta]
  defstruct @enforce_keys

  @type row :: %{keyword: String.t(), value: String.t(), line: pos_integer()}
  @type t :: %__MODULE__{
          sinex: SinexHeader.t() | nil,
          file_reference: [row()],
          description: [row()],
          dcb_meta: keyword() | nil
        }

  @doc """
  The values of the rows of `BIAS/DESCRIPTION` with `keyword`, in the order of the file.
  """
  @spec description_values(t(), String.t()) :: [String.t()]
  def description_values(%__MODULE__{description: rows}, keyword), do: values(rows, keyword)

  @doc """
  The values of the rows of `FILE/REFERENCE` with `keyword`, in the order of the file.
  """
  @spec file_reference_values(t(), String.t()) :: [String.t()]
  def file_reference_values(%__MODULE__{file_reference: rows}, keyword), do: values(rows, keyword)

  defp values(rows, keyword), do: for(%{keyword: ^keyword, value: value} <- rows, do: value)

  @doc false
  def from_fields(fields) do
    struct!(__MODULE__, %{fields | sinex: sinex(fields.sinex), dcb_meta: dcb_meta(fields.dcb_meta)})
  end

  @doc false
  def civil(nil), do: nil

  def civil({year, day_of_year, second_of_day}) do
    # Second 86400 is the following midnight.
    day = year |> Date.new!(1, 1) |> Date.add(day_of_year - 1)
    day |> NaiveDateTime.new!(~T[00:00:00]) |> NaiveDateTime.add(second_of_day, :second)
  end

  defp sinex(nil), do: nil
  defp sinex(fields), do: struct!(SinexHeader, %{fields | creation_epoch: civil(fields.creation_epoch)})

  defp dcb_meta(nil), do: nil

  defp dcb_meta(fields) do
    stated = [pair: {fields.obs1, fields.obs2}, year: fields.year, month: fields.month, time_scale: fields.time_scale]
    if fields.receiver_system, do: stated ++ [receiver_system: fields.receiver_system], else: stated
  end
end

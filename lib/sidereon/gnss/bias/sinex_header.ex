defmodule Sidereon.GNSS.Bias.SinexHeader do
  @moduledoc """
  The first line of a Bias-SINEX file.

  The fields hold the text of the file, `nil` for one that the line does not have, which only
  a read with `policy: :lenient` accepts.

    * `:version` - such as `"1.00"`.
    * `:file_agency`, `:data_agency` - who made the file and who provided the data.
    * `:creation_time`, `:start`, `:end` - epochs such as `"2026:133:00000"`, which
      `Sidereon.GNSS.Bias.parse_epoch/1` reads.
    * `:creation_epoch` - `:creation_time` as a date and time, `nil` where it is not one.
    * `:mode` - `"A"` for absolute and `"R"` for relative biases. In a header made with
      `Sidereon.GNSS.Bias.set_sinex_header/2` it is `nil`, as is the number of estimates: the
      writer states both from the records.
    * `:estimate_count` - the stated number of estimates, and `:estimate_count_value` the same
      as an integer, `nil` where the text is not a number.
  """

  @enforce_keys [
    :version,
    :file_agency,
    :creation_time,
    :creation_epoch,
    :data_agency,
    :start,
    :end,
    :mode,
    :estimate_count,
    :estimate_count_value
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          version: String.t(),
          file_agency: String.t() | nil,
          creation_time: String.t() | nil,
          creation_epoch: NaiveDateTime.t() | nil,
          data_agency: String.t() | nil,
          start: String.t() | nil,
          end: String.t() | nil,
          mode: String.t() | nil,
          estimate_count: String.t() | nil,
          estimate_count_value: non_neg_integer() | nil
        }
end

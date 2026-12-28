defmodule Sidereon.GNSS.Bias.SourceLine do
  @moduledoc """
  A line of the text a bias product was read from.

    * `:number` - the number of the line, from one.
    * `:raw` - the bytes of the line without its ending.
    * `:text` - the same as text. Bytes that are not UTF-8 are replaced in it.
    * `:terminator` - `:lf`, `:crlf`, or `:none` for a last line without an ending.
    * `:role` - what the reader took the line for: `:header`, `:footer`, `:comment`, `:blank`,
      `:block_start`, `:block_end`, `{:file_reference, index}` and `{:description, index}` for
      the rows of `Sidereon.GNSS.Bias.header/1`, `{:record, index}` for those of
      `Sidereon.GNSS.Bias.records/1`, `:skipped` for a row that was not read as a record,
      `:block_body` for a row of a block that is kept as it is, `:outside` for a line outside
      every block, and `:text` for the title and the headings of a CODE DCB file. An index
      starts at zero.
  """

  @enforce_keys [:number, :text, :raw, :terminator, :role]
  defstruct @enforce_keys

  @type role ::
          :header
          | :footer
          | :comment
          | :blank
          | :block_start
          | :block_end
          | {:file_reference, non_neg_integer()}
          | {:description, non_neg_integer()}
          | {:record, non_neg_integer()}
          | :skipped
          | :block_body
          | :outside
          | :text

  @type t :: %__MODULE__{
          number: pos_integer(),
          text: String.t(),
          raw: binary(),
          terminator: :lf | :crlf | :none,
          role: role()
        }
end

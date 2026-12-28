defmodule Sidereon.GNSS.RINEX.NavFile.Entry do
  @moduledoc """
  One block of the body of a navigation file.

  `item` is what the block holds:

    * `Sidereon.GNSS.Broadcast.DetailedRecord` - GPS, QZSS, Galileo, BeiDou D1/D2 and NavIC
      LNAV records;
    * `Sidereon.GNSS.Broadcast.ModernBroadcastRecord` - BeiDou CNAV-1/2/3 and NavIC L1;
    * `Sidereon.GNSS.Broadcast.GlonassRecord` and `Sidereon.GNSS.Broadcast.SbasRecord`;
    * `Sidereon.GNSS.RINEX.NavFile.SystemTimeOffset`,
      `Sidereon.GNSS.RINEX.NavFile.EarthOrientation`,
      `Sidereon.GNSS.RINEX.NavFile.IonosphereFrame` and
      `Sidereon.GNSS.RINEX.NavFile.NavicNequick`;
    * `Sidereon.GNSS.RINEX.NavFile.UndecodedBlock` - a block kept as text.

  `text` are the lines of the block as read, `[]` for an entry built with `new/1`. The writer
  gives them again while they still read as `item`; otherwise it writes `item`. To write a
  changed record, change `item`:

      entry = %{entry | item: %{entry.item | fit_interval_s: nil}}

  Epochs, weeks and seconds of week belong together: `toc`, `toe`, `clock.toc_sow` and
  `elements.toe_sow` of a record are changed together, and the writer refuses a record in
  which they disagree. A version without a place for a field refuses the record that states it
  and names the field; setting the field to `nil` (`cnav.flags` of a CNAV record for
  instance) is the caller's decision to write the record without it.

  `line` (the line in the file read, 0 for a built entry), `kind`, `system` (the letter of the
  system, `nil` where the block names none) and `departures` (what departs from the format in
  the block, as text) describe what was read and have no effect on what is written.
  """

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.RINEX.NavFile
  alias Sidereon.GNSS.RINEX.NavFile.Codec

  @enforce_keys [:item]
  defstruct [:item, line: 0, kind: nil, system: nil, departures: [], text: [], origin: nil]

  @type kind :: :ephemeris | :system_time_offset | :earth_orientation | :ionosphere | :stray
  @type item ::
          Broadcast.DetailedRecord.t()
          | Broadcast.ModernBroadcastRecord.t()
          | Broadcast.GlonassRecord.t()
          | Broadcast.SbasRecord.t()
          | NavFile.SystemTimeOffset.t()
          | NavFile.EarthOrientation.t()
          | NavFile.IonosphereFrame.t()
          | NavFile.NavicNequick.t()
          | NavFile.UndecodedBlock.t()

  @typedoc "`origin` is internal: the block of the file the entry was read from."
  @type t :: %__MODULE__{
          item: item(),
          line: non_neg_integer(),
          kind: kind() | nil,
          system: String.t() | nil,
          departures: [String.t()],
          text: [String.t()],
          origin: term()
        }

  @doc """
  An entry that holds `item`.

  Refuses an item with a field of another type with
  `{:error, {:invalid_field, name}}`, and one that is no item of a file, such as an ionosphere
  frame whose values form no model, with `{:error, {:invalid_input, text}}`. Whether a file of
  a given version can hold it is checked by `Sidereon.GNSS.RINEX.NavFile.add_entry/2`.
  """
  @spec new(item()) :: {:ok, t()} | {:error, term()}
  def new(item), do: Codec.new_entry(item)
end

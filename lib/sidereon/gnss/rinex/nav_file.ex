defmodule Sidereon.GNSS.RINEX.NavFile do
  @moduledoc """
  A whole RINEX 2, 3 or 4 navigation file: its header and every block of its body, in order.

  `Sidereon.GNSS.Broadcast` reads a file into a store that is asked for satellite states. This
  module reads it into plain data, with everything the file states: the header records, the
  records of every system, the RINEX 4 system time offsets, Earth orientation and ionosphere
  frames, and the text of the blocks that are not decoded.

      {:ok, file} = Sidereon.GNSS.RINEX.NavFile.load("BRD400DLR_S_20261800000_01H_MN.rnx")
      file.header.version
      Sidereon.GNSS.RINEX.NavFile.earth_orientations(file)

  ## Writing

  `encode/1` gives the text of a file. A header or an entry that is as it was read is written
  with the lines it was read from, so an unchanged file is written as it was. What was changed
  or built in code is formatted from its fields.

      gps = Enum.filter(file.entries, &(&1.system == "G"))
      {:ok, text} = Sidereon.GNSS.RINEX.NavFile.encode(%{file | entries: gps})

  A value the version of the header has no place for is refused, never left out:
  `{:error, {:invalid_entry, index, {:not_representable, line, reason}}}` names the entry, its
  line in the file read (0 for a built one) and the field. The same record can be written once
  the caller sets that field to `nil`.
  """

  alias Sidereon.GNSS.Broadcast.NavDiagnostic
  alias Sidereon.GNSS.RINEX.NavFile.Codec
  alias Sidereon.GNSS.RINEX.NavFile.EarthOrientation
  alias Sidereon.GNSS.RINEX.NavFile.Entry
  alias Sidereon.GNSS.RINEX.NavFile.Header
  alias Sidereon.GNSS.RINEX.NavFile.IonoRow
  alias Sidereon.GNSS.RINEX.NavFile.IonosphereFrame
  alias Sidereon.GNSS.RINEX.NavFile.NavicNequick
  alias Sidereon.GNSS.RINEX.NavFile.SystemTimeOffset
  alias Sidereon.GNSS.RINEX.NavFile.UndecodedBlock
  alias Sidereon.Validation.Terms

  @enforce_keys [:header]
  defstruct [:header, entries: [], crlf: false, final_newline: true, header_departures: []]

  @typedoc """
  `crlf` is whether the lines end in CR LF, and `final_newline` whether the last line has an
  end; the file is written the same way. `header_departures` are the header records whose
  values cannot be read, which are kept in `header.other_records`.
  """
  @type t :: %__MODULE__{
          header: Header.t(),
          entries: [Entry.t()],
          crlf: boolean(),
          final_newline: boolean(),
          header_departures: [NavDiagnostic.t()]
        }

  @doc """
  Read the text of a navigation file.

  A block that cannot be read is an entry with an
  `Sidereon.GNSS.RINEX.NavFile.UndecodedBlock` and its text; only a header that is none is an
  error.
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, term()}
  def parse(text) do
    with {:ok, text} <- Terms.text(text, fn _ -> :invalid_input end), do: Codec.parse(text)
  end

  @doc "Read a navigation file from disk, as `parse/1` does its text."
  @spec load(Path.t()) :: {:ok, t()} | {:error, term()}
  def load(path) do
    with {:ok, path} <- Terms.binary(path, fn _ -> :invalid_input end),
         {:ok, text} <- File.read(path) do
      parse(text)
    end
  end

  @doc """
  The text of `file`.

  Errors are `{:not_representable, 0, reason}` for the header, `{:invalid_field, name}` for a
  field of the header with a value of another type, and `{:invalid_entry, index, reason}` for
  the entry at `index`, with the same reasons.
  """
  @spec encode(t()) :: {:ok, String.t()} | {:error, term()}
  def encode(%__MODULE__{} = file), do: Codec.encode(file)
  def encode(_file), do: {:error, :invalid_input}

  @doc """
  `file` with `entry_or_item` after its entries.

  The entry is checked as `encode/1` checks it, by the version and the type of the header. One
  the file cannot hold is refused with the reason of the writer, such as
  `{:error, {:not_representable, 0, reason}}`, and nothing is added.
  """
  @spec add_entry(t(), Entry.t() | Entry.item()) :: {:ok, t()} | {:error, term()}
  def add_entry(%__MODULE__{} = file, %Entry{} = entry) do
    with {:ok, entries} <- Terms.list(file.entries, fn _ -> {:invalid_field, :entries} end),
         :ok <- Codec.check_entry(file.header, entry) do
      {:ok, %{file | entries: entries ++ [entry]}}
    end
  end

  def add_entry(%__MODULE__{} = file, item) do
    with {:ok, entry} <- Entry.new(item), do: add_entry(file, entry)
  end

  def add_entry(_file, _entry), do: {:error, :invalid_input}

  @doc """
  `file` with these ionosphere coefficient records in its header, and with the sets they form
  in `header.iono`.

  A later record of a label replaces an earlier one, a Klobuchar set takes both of its
  records, and a record whose label names no set is kept. An empty list leaves the header
  without coefficients. A record without a coefficient its set takes, or that an
  `IONOSPHERIC CORR` line cannot state, is refused with `{:error, {:invalid_input, text}}`.
  """
  @spec set_iono_rows(t(), [IonoRow.t()]) :: {:ok, t()} | {:error, term()}
  def set_iono_rows(%__MODULE__{} = file, rows) do
    with {:ok, header} <- Codec.set_iono_rows(file.header, rows), do: {:ok, %{file | header: header}}
  end

  def set_iono_rows(_file, _rows), do: {:error, :invalid_input}

  @doc """
  Every departure from the format that was read through, header records first.
  """
  @spec departures(t()) :: [NavDiagnostic.t()]
  def departures(%__MODULE__{} = file) do
    file.header_departures ++
      for entry <- file.entries, message <- entry.departures do
        %NavDiagnostic{line: entry.line, satellite: satellite(entry), message: message}
      end
  end

  @doc "The records and frames of `file` without their entries, in order."
  @spec items(t()) :: [Entry.item()]
  def items(%__MODULE__{entries: entries}), do: Enum.map(entries, & &1.item)

  @doc "The RINEX 4 system time offset frames, in order."
  @spec system_time_offsets(t()) :: [SystemTimeOffset.t()]
  def system_time_offsets(%__MODULE__{} = file), do: items_of(file, [SystemTimeOffset])

  @doc "The RINEX 4 Earth orientation frames, in order."
  @spec earth_orientations(t()) :: [EarthOrientation.t()]
  def earth_orientations(%__MODULE__{} = file), do: items_of(file, [EarthOrientation])

  @doc "The RINEX 4 ionosphere frames, in order."
  @spec ionosphere_frames(t()) :: [IonosphereFrame.t() | NavicNequick.t()]
  def ionosphere_frames(%__MODULE__{} = file), do: items_of(file, [IonosphereFrame, NavicNequick])

  @doc "The entries kept as text only, in order."
  @spec undecoded(t()) :: [Entry.t()]
  def undecoded(%__MODULE__{entries: entries}), do: Enum.filter(entries, &is_struct(&1.item, UndecodedBlock))

  defp items_of(file, modules), do: for(item <- items(file), item.__struct__ in modules, do: item)

  defp satellite(%Entry{item: %UndecodedBlock{satellite: satellite}}), do: satellite
  defp satellite(%Entry{item: item, system: system}), do: item.satellite_id || system || ""
end

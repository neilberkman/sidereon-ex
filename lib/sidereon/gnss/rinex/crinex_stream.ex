defmodule Sidereon.GNSS.RINEX.CrinexStream do
  @moduledoc """
  A Hatanaka (CRINEX) observation file as a sequence of records, without the differences
  of the compression.

  `Sidereon.GNSS.RINEX.Observations.parse_crinex/1` reads the observations of such a file.
  This module shows what the file holds, value for value, and writes it again.

    * `:version` - 1 for a compressed RINEX 2 file, 3 for RINEX 3 and 4
    * `:header` - the lines of the RINEX header
    * `:records` - `{:epoch, epoch}` and `{:event, event}` in the order of the file

  An epoch has the `:descriptor` (the epoch line of the RINEX file with the list of the
  satellites), the `:clock` offset and the `:picoseconds` as written, or `nil`, and
  `:satellites`: the `:satellite`, its `:values` and its `:flags`. The values are integers
  in thousandths of the unit of the file, `nil` for a blank, and the flags the loss-of-lock
  and strength digits of the values as text. An event has its `:descriptor` and its
  `:lines`.
  """

  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.Numbers

  @enforce_keys [:version, :header, :records]
  defstruct [:version, :header, :records]

  @type satellite :: %{satellite: String.t(), values: [integer() | nil], flags: String.t()}
  @type epoch :: %{
          descriptor: String.t(),
          clock: integer() | nil,
          picoseconds: String.t() | nil,
          satellites: [satellite()]
        }
  @type event :: %{descriptor: String.t(), lines: [String.t()]}
  @type t :: %__MODULE__{version: 1 | 3, header: [String.t()], records: [{:epoch, epoch()} | {:event, event()}]}

  @doc "Read the text of a CRINEX file."
  @spec parse(binary()) :: {:ok, t()} | {:error, term()}
  def parse(text) when is_binary(text) do
    case NIF.crinex_stream_parse(text) do
      {:error, _reason} = error -> error
      {version, header, records} -> {:ok, %__MODULE__{version: version, header: header, records: records}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :crinex_stream_parse)
  end

  @doc """
  Write a stream as CRINEX text.

  Every value is written in full, without differences to the epochs before, so the text is
  longer than that of `RNX2CRX` and gives the same RINEX file. A stream that would read back
  as another one is refused: `{:error, {:not_representable, index}}` names the record, and
  a text in place of the index says why the result cannot be read.
  """
  @spec encode(t()) :: {:ok, String.t()} | {:error, term()}
  def encode(%__MODULE__{version: version, header: header, records: records}) do
    with {:ok, version} <- Numbers.integer(version, :u8, on_error: fn _ -> "unknown CRINEX version" end),
         do: NIF.crinex_stream_encode({version, header, records})
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :crinex_stream_encode)
  end
end

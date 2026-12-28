defmodule Sidereon.GNSS.RTCM.Decoder do
  @moduledoc """
  Decodes an RTCM 3 byte stream that arrives in parts.

  A decoder keeps the beginning of a frame until the rest arrives, so the parts may end
  anywhere. It holds this state itself: `push/2` changes the decoder, and one decoder
  belongs to one stream.

      decoder = Sidereon.GNSS.RTCM.Decoder.new()
      messages = Sidereon.GNSS.RTCM.Decoder.push(decoder, bytes)
      last = Sidereon.GNSS.RTCM.Decoder.finish(decoder)

  `Sidereon.GNSS.RTCM.decode_stream/2` decodes a stream that is complete.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.GNSS.RTCM
  alias Sidereon.NIF

  @enforce_keys [:handle]
  defstruct [:handle]

  @type t :: %__MODULE__{handle: reference()}

  @typedoc "The message of a frame, or why a frame with a right checksum was not read."
  @type result :: {:ok, RTCM.message()} | {:error, term()}

  @doc """
  An empty decoder.

  Option: `:policy` - `:strict` (the default) does not read a frame that departs from the
  format, `:lenient` reads it and lists the departure in `diagnostics/1`.
  """
  @spec new(keyword()) :: t()
  @option_keys {[:policy], raise: true}
  def new(opts \\ []) do
    case Keyword.get(opts, :policy, :strict) do
      policy when policy in [:strict, :lenient] ->
        %__MODULE__{handle: NIF.rtcm_assembler_new(Atom.to_string(policy))}

      other ->
        raise ArgumentError, "unknown RTCM policy #{inspect(other)}; expected :strict or :lenient"
    end
  end

  @doc "Take the next bytes of the stream and return the messages that they complete."
  @spec push(t(), binary()) :: [result()]
  def push(%__MODULE__{handle: handle}, bytes) when is_binary(bytes), do: NIF.rtcm_assembler_push_all(handle, bytes)

  @doc """
  The messages in the bytes that wait for the rest of a frame, at the end of the stream.

  A byte that looked like the start of a long frame can hide a whole frame behind it. The
  decoder is empty afterwards.
  """
  @spec finish(t()) :: [result()]
  def finish(%__MODULE__{handle: handle}), do: NIF.rtcm_assembler_finish(handle)

  @doc """
  What was passed over since the start, as `Sidereon.GNSS.RTCM.decode_stream/2` reports it.
  The offsets count from the first byte of the stream.
  """
  @spec diagnostics(t()) :: RTCM.diagnostics()
  def diagnostics(%__MODULE__{handle: handle}), do: handle |> NIF.rtcm_assembler_diagnostics() |> elem(1)

  @doc "The number of bytes that wait for the rest of their frame."
  @spec retained_length(t()) :: non_neg_integer()
  def retained_length(%__MODULE__{handle: handle}), do: handle |> NIF.rtcm_assembler_diagnostics() |> elem(0)
end

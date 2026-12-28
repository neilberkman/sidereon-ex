defmodule Sidereon.SGP4.DecayLatch do
  @moduledoc """
  The first decay of a satellite, kept from one call to the next.

  SGP4 can fail for a time after the decay and give a state again for a later one. A
  latch given to `Sidereon.SGP4.propagate_with_decay_latch/3` remembers the first
  failure, and all times beyond it are errors, in that call and in later ones. Times
  before the epoch of the elements count on their own.

      {:ok, latch} = Sidereon.SGP4.DecayLatch.new()

      for minutes <- 0..20_160//10 do
        {:ok, [result]} =
          Sidereon.SGP4.propagate_with_decay_latch(elements, [minutes], decay_latch: latch)

        result
      end

  A latch belongs to one element set. Make one for each satellite, and call `clear/1`
  before it goes with newer elements. The calls that take it change it, in whatever
  process they run, and calls at the same time run one after the other.
  """

  alias Sidereon.NIF

  @enforce_keys [:handle]
  defstruct [:handle]

  @type t :: %__MODULE__{handle: reference()}

  @doc "A latch that has seen no decay."
  @spec new() :: {:ok, t()}
  def new, do: {:ok, %__MODULE__{handle: NIF.sgp4_decay_latch_new()}}

  @doc """
  The first time of decay, in minutes since the epoch of the elements, or `nil`.

  It is the earliest one after the epoch, and without such a one the nearest before it.
  """
  @spec first_failing_minutes(t()) :: float() | nil
  def first_failing_minutes(%__MODULE__{handle: handle}), do: NIF.sgp4_decay_latch_first_failing_minutes(handle)

  @doc "Forget the decay."
  @spec clear(t()) :: :ok
  def clear(%__MODULE__{handle: handle}), do: NIF.sgp4_decay_latch_clear(handle)
end

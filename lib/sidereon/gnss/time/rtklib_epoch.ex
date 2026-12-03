defmodule Sidereon.GNSS.Time.RtklibEpoch do
  @moduledoc """
  Continuous epoch retaining whole J2000 seconds and a separate fractional second
  for RTKLIB time arithmetic.

  Use `equal?/2` for value equality.
  """

  alias Sidereon.NIF
  alias Sidereon.NifCall

  @derive {Inspect, except: [:handle]}
  @enforce_keys [:handle, :whole_j2000_s, :fraction_s]
  defstruct [:handle, :whole_j2000_s, :fraction_s]

  @type t :: %__MODULE__{
          handle: reference(),
          whole_j2000_s: integer(),
          fraction_s: float()
        }

  @doc """
  Construct an RTKLIB epoch from whole J2000 seconds and a fractional second in `[0, 1)`.
  """
  @spec new(integer(), number()) :: {:ok, t()} | {:error, term()}
  def new(whole_j2000_s, fraction_s) when is_integer(whole_j2000_s) and is_number(fraction_s) do
    with {:ok, handle} <- NIF.rtklib_epoch_new(whole_j2000_s, fraction_s / 1.0) do
      {:ok, from_handle(handle)}
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :rtklib_epoch_new)
  end

  def new(_whole_j2000_s, _fraction_s), do: {:error, :invalid_rtklib_epoch}

  @doc """
  Construct an RTKLIB epoch from a continuous civil date and time (such as GPST).
  """
  @spec from_civil(integer(), integer(), integer(), integer(), integer(), number()) ::
          {:ok, t()} | {:error, term()}
  def from_civil(year, month, day, hour, minute, second)
      when is_integer(year) and is_integer(month) and is_integer(day) and is_integer(hour) and is_integer(minute) and
             is_number(second) do
    with {:ok, handle} <- NIF.rtklib_epoch_from_civil(year, month, day, hour, minute, second / 1.0) do
      {:ok, from_handle(handle)}
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :rtklib_epoch_from_civil)
  end

  def from_civil(_year, _month, _day, _hour, _minute, _second), do: {:error, :invalid_rtklib_epoch}

  @doc """
  Return `{whole_j2000_s, fraction_s}` retaining the separate fractional second.
  """
  @spec parts(t()) :: {integer(), float()}
  def parts(%__MODULE__{handle: handle}), do: NIF.rtklib_epoch_parts(handle)

  @doc """
  Add elapsed seconds to the fractional part and carry into the whole-second field.
  """
  @spec checked_add_seconds(t(), number()) :: {:ok, t()} | {:error, term()}
  def checked_add_seconds(%__MODULE__{handle: handle}, delta_s) when is_number(delta_s) do
    with {:ok, updated} <- NIF.rtklib_epoch_checked_add_seconds(handle, delta_s / 1.0) do
      {:ok, from_handle(updated)}
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :rtklib_epoch_checked_add_seconds)
  end

  def checked_add_seconds(_epoch, _delta_s), do: {:error, :invalid_rtklib_epoch}

  @doc """
  Return the elapsed seconds from `earlier` to `later` using split-second arithmetic.
  """
  @spec seconds_since(t(), t()) :: float()
  def seconds_since(%__MODULE__{handle: later}, %__MODULE__{handle: earlier}),
    do: NIF.rtklib_epoch_seconds_since(later, earlier)

  @doc """
  Compare two RTKLIB epochs by value.
  """
  @spec equal?(t(), t()) :: boolean()
  def equal?(%__MODULE__{handle: left}, %__MODULE__{handle: right}), do: NIF.rtklib_epoch_equal(left, right)

  @doc false
  @spec from_handle(reference()) :: t()
  def from_handle(handle) do
    {whole_j2000_s, fraction_s} = NIF.rtklib_epoch_parts(handle)

    %__MODULE__{
      handle: handle,
      whole_j2000_s: whole_j2000_s,
      fraction_s: fraction_s
    }
  end
end

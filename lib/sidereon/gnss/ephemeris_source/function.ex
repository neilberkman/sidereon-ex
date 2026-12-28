defmodule Sidereon.GNSS.EphemerisSource.Function do
  @moduledoc """
  A function of the caller as an ephemeris source.

      {:ok, source} =
        Sidereon.GNSS.EphemerisSource.Function.new(fn satellite, t_j2000_s, remainder_s ->
          case MyOrbits.state(satellite, t_j2000_s + remainder_s) do
            {position_m, clock_s} -> %{position_m: position_m, clock_s: clock_s}
            nil -> nil
          end
        end)

      Sidereon.GNSS.Positioning.solve(source, observations, epoch)

  Every function that takes a `t:Sidereon.GNSS.EphemerisSource.t/0` takes one.

  ## The function

  It gets the satellite, such as `"G05"`, the time in seconds since J2000 in the time scale
  of the source, and the remainder of that time below a microsecond that a float of this
  size cannot hold. It returns `nil` for a satellite without a state at that time, which a
  solve treats as one without ephemeris, or a map:

    * `:position_m` - the earth-fixed position `{x, y, z}` in metres. Required.
    * `:clock_s` - the offset of the satellite clock in seconds, positive when it is ahead.
      A position solve leaves out a satellite without a clock.
    * `:velocity_m_s` - the earth-fixed velocity `{vx, vy, vz}`. Without it the velocity
      comes from the positions half a second before and after.
    * `:group_delay_s` - the delay that a single-frequency pseudorange takes.
    * `:clock_relativity_s` - the term that a position solve adds to `:clock_s`,
      `-2 r.v / c^2` for a clock that leaves it out, as the clocks of SP3 products do. Leave
      it out for a clock that contains it.
    * `:variance_m2` - the variance of the range error from position and clock, 0 without it.

  Another value, such as a map with an unknown key or a number that is negative where it
  cannot be, raises `ArgumentError` out of the call.

  ## Where it runs

  The function runs in the process that calls the solve or the prediction, one call after
  the other. It sees the process dictionary and the messages of that process and may call
  Sidereon itself. The native calculation waits on a thread of its own and holds no
  scheduler meanwhile. When the function raises, throws or exits, the calculation ends and
  the calling process gets the failure as it was. When the calling process ends, so does
  the calculation.

  Every value costs an exchange of messages, so a solve takes longer than over a product.
  A batch of epochs runs one after the other. The same state may be asked for again; the
  function has to give the same answer.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.GNSS.Time
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.Terms

  @typedoc "What the function returns for a satellite with a state."
  @type state :: %{
          required(:position_m) => {number(), number(), number()},
          optional(:clock_s) => number() | nil,
          optional(:velocity_m_s) => {number(), number(), number()} | nil,
          optional(:group_delay_s) => number() | nil,
          optional(:clock_relativity_s) => number() | nil,
          optional(:variance_m2) => number() | nil
        }

  @type state_function :: (satellite :: String.t(), t_j2000_s :: float(), remainder_s :: float() -> state() | nil)

  @enforce_keys [:state]
  defstruct [:state, clock_includes_relativity: false, time_scale: nil]

  @type t :: %__MODULE__{
          state: state_function(),
          clock_includes_relativity: boolean(),
          time_scale: Time.time_scale() | nil
        }

  @optional_numbers [:clock_s, :group_delay_s, :clock_relativity_s, :variance_m2]
  @keys [:position_m, :velocity_m_s | @optional_numbers]

  @doc """
  Make a source of `state`, a function of three arguments.

  Options:

    * `:clock_includes_relativity` - whether the clocks contain the relativistic
      correction, `false` by default. A precise point position adds the correction when they
      do not.
    * `:time_scale` - the time scale of the times that the function gets, such as `:gpst`.
      The solves over observation files convert their epochs to it. Without it they keep the
      scale of the file.
  """
  @spec new(state_function(), keyword()) :: {:ok, t()} | {:error, term()}
  @option_keys [:clock_includes_relativity, :time_scale]
  def new(state, opts \\ [])

  def new(state, opts) when is_function(state, 3) do
    relativity = Keyword.get(opts, :clock_includes_relativity, false)

    with {:ok, relativity} <- Terms.boolean(relativity, fn _ -> {:invalid_option, :clock_includes_relativity} end),
         {:ok, _abbreviation} <- scale(opts[:time_scale]) do
      {:ok, %__MODULE__{state: state, clock_includes_relativity: relativity, time_scale: opts[:time_scale]}}
    end
  end

  def new(_state, _opts), do: {:error, {:invalid_option, :state}}

  @doc false
  @spec to_nif_term(t()) :: {:ok, term()} | {:error, term()}
  def to_nif_term(%__MODULE__{state: state, clock_includes_relativity: relativity} = source)
      when is_function(state, 3) and is_boolean(relativity) do
    with {:ok, abbreviation} <- scale(source.time_scale) do
      {:ok, {:function, &checked(state.(&1, &2, &3)), relativity, abbreviation}}
    end
  end

  def to_nif_term(%__MODULE__{}), do: {:error, :invalid_source}

  defp scale(nil), do: {:ok, nil}

  defp scale(scale) do
    case Time.scale_abbrev(scale) do
      {:ok, abbreviation} -> {:ok, abbreviation}
      {:error, _reason} -> {:error, {:invalid_option, :time_scale}}
    end
  end

  defp checked(nil), do: nil

  defp checked(%{} = state) when not is_struct(state) do
    if Map.keys(state) -- @keys != [], do: refuse(state)

    with {:ok, position} <- Numbers.finite_vec3(state[:position_m]),
         {:ok, velocity} <- velocity(state[:velocity_m_s]),
         {:ok, numbers} <- numbers(state),
         variance when variance >= 0.0 <- numbers.variance_m2 || 0.0 do
      Map.merge(numbers, %{position_m: position, velocity_m_s: velocity, variance_m2: variance})
    else
      _other -> refuse(state)
    end
  end

  defp checked(state), do: refuse(state)

  defp velocity(nil), do: {:ok, nil}
  defp velocity(velocity), do: Numbers.finite_vec3(velocity)

  defp numbers(state) do
    Enum.reduce_while(@optional_numbers, {:ok, %{}}, fn key, {:ok, numbers} ->
      case Numbers.optional_finite_float(state[key], []) do
        {:ok, number} -> {:cont, {:ok, Map.put(numbers, key, number)}}
        error -> {:halt, error}
      end
    end)
  end

  @spec refuse(term()) :: no_return()
  defp refuse(state) do
    raise ArgumentError,
          "the state function of an ephemeris source must return nil or a map with :position_m and " <>
            "finite numbers for its other keys, got: #{inspect(state)}"
  end
end

defmodule Sidereon.GNSS.EphemerisSource.WithIonosphere do
  @moduledoc """
  An ephemeris source with ionosphere coefficients of the caller.

  A solve that corrects the ionosphere takes these coefficients in the place of those of the
  source, at every epoch, where its options state none. The assembly of observation files
  puts them in its inputs. They are the coefficients of a product that the source does not
  hold, or the QZSS and NavIC sets, for which the solves have no option. To keep the sets of
  a navigation product beside others, state them too. The grid of an
  `Sidereon.GNSS.SBAS.CorrectedEphemeris` is not used either.

  A satellite without a set of its own takes the GPS set. A Klobuchar set of eight zeros
  counts as not stated.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.Validation.Numbers

  @klobuchar [:gps, :beidou, :qzss_wide_area, :qzss_japan_area, :navic]
  @sets @klobuchar ++ [:galileo, :navic_l1]

  @typedoc "Klobuchar coefficients."
  @type klobuchar :: %{alpha: tuple4(), beta: tuple4()}

  @type tuple4 :: {number(), number(), number(), number()}

  @typedoc """
  The set of the NavIC L1 message with the area that the message states for it: the least
  and the greatest longitude and latitude of the receiver in degrees.
  """
  @type navic_l1 :: %{
          alpha: tuple4(),
          beta: tuple4(),
          longitude_deg: {number(), number()},
          latitude_deg: {number(), number()}
        }

  @enforce_keys [:source, :sets]
  defstruct [:source, :sets]

  @type t :: %__MODULE__{source: EphemerisSource.t(), sets: %{atom() => term()}}

  @doc """
  Put the ionosphere coefficients `sets` in the place of those of `source`.

  At least one set has to be stated:

    * `:gps`, `:beidou` - Klobuchar coefficients `%{alpha: tuple4, beta: tuple4}`, such as a
      `Sidereon.GNSS.Broadcast.KlobucharAlphaBeta`. The delay of the BeiDou set is that on B1I.
    * `:galileo` - the NeQuick-G coefficients `{ai0, ai1, ai2}`
    * `:qzss_wide_area` - for receivers from 60 deg S to 60 deg N and from 90 deg E to 180 deg E
    * `:qzss_japan_area` - for receivers from 22 deg N to 50 deg N and from 110 deg E to
      160 deg E. Inside this area it is taken before the one for the wide area.
    * `:navic` - for receivers from the equator to 40 deg N and from 60 deg E to 105 deg E. The
      delay is that on L5.
    * `:navic_l1` - as `:navic`, with `:longitude_deg` and `:latitude_deg` for its area,
      where it is taken before `:navic`

  Of another `WithIonosphere` the source inside is taken, and `sets` replace its sets.
  """
  @spec new(EphemerisSource.t(), keyword()) :: {:ok, t()} | {:error, term()}
  @option_keys @sets
  def new(source, sets)

  def new(%__MODULE__{source: source}, sets), do: new(source, sets)

  def new(source, sets) do
    with {:ok, _term} <- EphemerisSource.to_nif_term(source),
         {:ok, sets} <- normalize(sets) do
      {:ok, %__MODULE__{source: source, sets: sets}}
    end
  end

  @doc false
  @spec to_nif_term(t()) :: {:ok, term()} | {:error, term()}
  def to_nif_term(%__MODULE__{source: %__MODULE__{}}), do: {:error, :invalid_source}

  def to_nif_term(%__MODULE__{source: source, sets: sets}) do
    with {:ok, inner} <- EphemerisSource.to_nif_term(source) do
      terms = Map.new(@sets, fn name -> {name, term(name, sets[name])} end)
      {:ok, {:with_ionosphere, inner, terms}}
    end
  end

  defp normalize([]), do: {:error, {:missing_field, :gps}}

  defp normalize(sets) do
    Enum.reduce_while(sets, {:ok, %{}}, fn {name, set}, {:ok, normalized} ->
      case set(name, set) do
        {:ok, set} -> {:cont, {:ok, Map.put(normalized, name, set)}}
        _refused -> {:halt, {:error, {:invalid_option, name}}}
      end
    end)
  end

  defp set(:galileo, set), do: Numbers.finite_vec3(set)

  defp set(:navic_l1, %{longitude_deg: longitude, latitude_deg: latitude} = set) do
    with {:ok, klobuchar} <- klobuchar(set),
         {:ok, longitude} <- least_and_greatest(longitude),
         {:ok, latitude} <- least_and_greatest(latitude) do
      {:ok, Map.merge(klobuchar, %{longitude_deg: longitude, latitude_deg: latitude})}
    end
  end

  defp set(:navic_l1, _set), do: :error
  defp set(_name, set), do: klobuchar(set)

  defp klobuchar(%{alpha: alpha, beta: beta}) do
    with {:ok, alpha} <- Numbers.finite_tuple4(alpha),
         {:ok, beta} <- Numbers.finite_tuple4(beta) do
      {:ok, %{alpha: alpha, beta: beta}}
    end
  end

  defp klobuchar(_set), do: :error

  defp least_and_greatest(limits) do
    case Numbers.finite_pair(limits) do
      {:ok, {least, greatest}} when least <= greatest -> {:ok, {least, greatest}}
      _refused -> :error
    end
  end

  defp term(_name, nil), do: nil
  defp term(:galileo, set), do: set
  defp term(:navic_l1, set), do: {{set.alpha, set.beta}, set.longitude_deg, set.latitude_deg}
  defp term(_name, set), do: {set.alpha, set.beta}
end

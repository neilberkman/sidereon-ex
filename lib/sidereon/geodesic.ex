defmodule Sidereon.Geodesic do
  @moduledoc """
  WGS84 geodesic direct and inverse solves.

  Angles are degrees and distances are metres at this boundary. The underlying
  solver is Karney's WGS84 geodesic implementation from `sidereon-core`.
  """

  alias Sidereon.GNSS.Ionosphere.Numeric
  alias Sidereon.NIF

  defmodule GeodesicError do
    @moduledoc """
    Invalid-input detail returned by geodesic solves.
    """

    @enforce_keys [:field, :reason]
    defstruct [:field, :reason]

    @type t :: %__MODULE__{field: String.t(), reason: String.t()}
  end

  @typedoc "Inverse geodesic result."
  @type inverse_result :: %{s12_m: float(), azi1_deg: float(), azi2_deg: float()}

  @typedoc "Direct geodesic result."
  @type direct_result :: %{lat2_deg: float(), lon2_deg: float(), azi2_deg: float()}

  @doc """
  Solve the WGS84 inverse geodesic problem.

  Inputs are point 1 latitude and longitude followed by point 2 latitude and
  longitude, all in degrees. Returns geodesic distance and forward azimuths.
  """
  @spec inverse(number(), number(), number(), number()) ::
          {:ok, inverse_result()} | {:error, GeodesicError.t()}
  def inverse(lat1_deg, lon1_deg, lat2_deg, lon2_deg) do
    case inverse_result(&NIF.geodesic_inverse/4, lat1_deg, lon1_deg, lat2_deg, lon2_deg) do
      {:ok, {s12_m, azi1_deg, azi2_deg}} ->
        {:ok, %{s12_m: s12_m, azi1_deg: azi1_deg, azi2_deg: azi2_deg}}

      {:error, error} ->
        {:error, error(error)}
    end
  end

  @doc """
  Solve the WGS84 direct geodesic problem.

  Inputs are point 1 latitude, longitude, forward azimuth, and geodesic distance.
  Returns point 2 latitude, longitude, and forward azimuth.
  """
  @spec direct(number(), number(), number(), number()) ::
          {:ok, direct_result()} | {:error, GeodesicError.t()}
  def direct(lat1_deg, lon1_deg, azi1_deg, s12_m) do
    case direct_result(&NIF.geodesic_direct/4, lat1_deg, lon1_deg, azi1_deg, s12_m) do
      {:ok, {lat2_deg, lon2_deg, azi2_deg}} ->
        {:ok, %{lat2_deg: lat2_deg, lon2_deg: lon2_deg, azi2_deg: azi2_deg}}

      {:error, error} ->
        {:error, error(error)}
    end
  end

  @type inverse_detailed_result :: %{
          azi1_deg: float(),
          azi2_deg: float(),
          s12_m: float(),
          a12_deg: float(),
          m12_m: float(),
          scale12: float(),
          scale21: float()
        }

  @doc """
  Solve the inverse problem with auxiliary arc `a12_deg`, reduced length
  `m12_m` in metres and geodesic scales `scale12` and `scale21`.
  """
  @spec inverse_detailed(number(), number(), number(), number()) ::
          {:ok, inverse_detailed_result()} | {:error, GeodesicError.t()}
  def inverse_detailed(lat1_deg, lon1_deg, lat2_deg, lon2_deg) do
    case inverse_result(&NIF.geodesic_inverse_detailed/4, lat1_deg, lon1_deg, lat2_deg, lon2_deg) do
      {:ok, result} -> {:ok, result}
      {:error, fields} -> {:error, error(fields)}
    end
  end

  @type direct_detailed_result :: %{
          lat2_deg: float(),
          lon2_deg: float(),
          azi2_deg: float(),
          s12_m: float(),
          a12_deg: float(),
          m12_m: float(),
          scale12: float(),
          scale21: float()
        }

  @doc """
  Solve the direct problem with auxiliary arc `a12_deg`, reduced length
  `m12_m` in metres and geodesic scales `scale12` and `scale21`.
  """
  @spec direct_detailed(number(), number(), number(), number()) ::
          {:ok, direct_detailed_result()} | {:error, GeodesicError.t()}
  def direct_detailed(lat1_deg, lon1_deg, azi1_deg, s12_m) do
    case direct_result(&NIF.geodesic_direct_detailed/4, lat1_deg, lon1_deg, azi1_deg, s12_m) do
      {:ok, result} -> {:ok, result}
      {:error, fields} -> {:error, error(fields)}
    end
  end

  defp inverse_result(solve, lat1, lon1, lat2, lon2) do
    with {:ok, lat1} <- number(lat1, "lat1_deg"),
         {:ok, lon1} <- number(lon1, "lon1_deg"),
         {:ok, lat2} <- number(lat2, "lat2_deg"),
         {:ok, lon2} <- number(lon2, "lon2_deg") do
      solve.(lat1, lon1, lat2, lon2)
    end
  end

  defp direct_result(solve, lat1, lon1, azi1, distance) do
    with {:ok, lat1} <- number(lat1, "lat1_deg"),
         {:ok, lon1} <- number(lon1, "lon1_deg"),
         {:ok, azi1} <- number(azi1, "azi1_deg"),
         {:ok, distance} <- number(distance, "s12_m") do
      solve.(lat1, lon1, azi1, distance)
    end
  end

  defp number(value, field) do
    case Numeric.float(value) do
      {:ok, _} = number -> number
      {:out_of_range, _} -> {:error, %{field: field, reason: "out_of_range"}}
      :not_a_number -> {:error, %{field: field, reason: "not_a_number"}}
    end
  end

  defp error(%{field: field, reason: reason}) do
    %GeodesicError{field: field, reason: reason}
  end
end

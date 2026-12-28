defmodule Sidereon.GNSS.EphemerisSource do
  @moduledoc """
  Unified ephemeris-source dispatch and optional-clock position queries across
  all GNSS ephemeris sources exposed by Sidereon (`SP3`, `Broadcast`,
  `PreciseEphemeris`, `Interpolant`, `InterpolantArtifact`,
  `PreciseInterpolantArtifact`, `Staleness.Sp3Selection`,
  `SSR.CorrectedEphemeris`, `SBAS.CorrectedEphemeris`, `EphemerisSource.Function`,
  `EphemerisSource.WithIonosphere`, and `SPP.RinexSppSource`).
  """

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.EphemerisSource.Function
  alias Sidereon.GNSS.EphemerisSource.WithIonosphere
  alias Sidereon.GNSS.PreciseEphemeris
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.PreciseEphemeris.InterpolantArtifact
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP.RinexSppSource
  alias Sidereon.GNSS.SSR
  alias Sidereon.GNSS.Staleness.Sp3Selection
  alias Sidereon.NIF
  alias Sidereon.NifCallback

  require NifCallback

  @type optional_clock_state :: %{
          position_m: {float(), float(), float()},
          clock_s: float() | nil,
          degraded: nil | :before_coverage | :after_coverage
        }

  @typedoc """
  An ephemeris source. Every position solve takes any of them.

  `SP3`, `PreciseEphemeris`, its interpolants and `Staleness.Sp3Selection` are precise
  products, without coefficients of the ionosphere. `Broadcast` is a navigation
  product. `SSR.CorrectedEphemeris` and `SBAS.CorrectedEphemeris` correct one, and
  `SPP.RinexSppSource` adds one to another source. `EphemerisSource.Function` is a
  function of the caller, and `EphemerisSource.WithIonosphere` puts ionosphere
  coefficients of the caller in the place of those of another source.
  """
  @type t ::
          SP3.t()
          | Broadcast.t()
          | PreciseEphemeris.t()
          | Interpolant.t()
          | InterpolantArtifact.t()
          | Sp3Selection.t()
          | SSR.CorrectedEphemeris.t()
          | SBAS.CorrectedEphemeris.t()
          | Function.t()
          | WithIonosphere.t()
          | RinexSppSource.t()

  @typedoc """
  An ephemeris source that observables can be predicted from: every one but
  `SPP.RinexSppSource`.
  """
  @type observable ::
          SP3.t()
          | Broadcast.t()
          | PreciseEphemeris.t()
          | Interpolant.t()
          | InterpolantArtifact.t()
          | Sp3Selection.t()
          | SSR.CorrectedEphemeris.t()
          | SBAS.CorrectedEphemeris.t()
          | Function.t()
          | WithIonosphere.t()

  @doc false
  @spec to_nif_term(term()) :: {:ok, term()} | {:error, :invalid_source}
  def to_nif_term(%SP3{handle: handle}) when is_reference(handle), do: {:ok, handle}
  def to_nif_term(%Broadcast{handle: handle}) when is_reference(handle), do: {:ok, handle}
  def to_nif_term(%PreciseEphemeris{handle: handle}) when is_reference(handle), do: {:ok, handle}
  def to_nif_term(%Interpolant{handle: handle}) when is_reference(handle), do: {:ok, handle}

  def to_nif_term(%InterpolantArtifact{interpolant: %Interpolant{handle: handle}}) when is_reference(handle),
    do: {:ok, handle}

  def to_nif_term(%Sp3Selection{sp3: %SP3{handle: handle}}) when is_reference(handle), do: {:ok, handle}

  def to_nif_term(%SSR.CorrectedEphemeris{} = source) do
    SSR.corrected_ephemeris_nif_term(source)
  end

  def to_nif_term(%SBAS.CorrectedEphemeris{} = source) do
    SBAS.corrected_ephemeris_nif_term(source)
  end

  def to_nif_term(%Function{} = source), do: Function.to_nif_term(source)
  def to_nif_term(%WithIonosphere{} = source), do: WithIonosphere.to_nif_term(source)

  # A source with navigation context wraps one without, and ionosphere coefficients of the
  # caller come last, so that none is wrapped twice.
  def to_nif_term(%RinexSppSource{ephemeris: %wrapper{}}) when wrapper in [RinexSppSource, WithIonosphere],
    do: {:error, :invalid_source}

  def to_nif_term(%RinexSppSource{ephemeris: ephemeris, broadcast: broadcast}) do
    with {:ok, inner} <- to_nif_term(ephemeris),
         {:ok, navigation} <- navigation_handle(broadcast),
         do: {:ok, {:rinex_spp, inner, navigation}}
  end

  def to_nif_term(_other), do: {:error, :invalid_source}

  defp navigation_handle(nil), do: {:ok, nil}
  defp navigation_handle(%Broadcast{handle: handle}) when is_reference(handle), do: {:ok, handle}
  defp navigation_handle(_other), do: {:error, :invalid_source}

  @doc false
  @spec observable_to_nif_term(term()) :: {:ok, term()} | {:error, :invalid_source}
  def observable_to_nif_term(%RinexSppSource{}), do: {:error, :invalid_source}
  def observable_to_nif_term(%WithIonosphere{source: %RinexSppSource{}}), do: {:error, :invalid_source}
  def observable_to_nif_term(source), do: to_nif_term(source)

  @doc """
  Evaluate ECEF position in metres and optional clock offset in seconds for
  `satellite_id` at `t_j2000_s`, using the record selected at
  `selection_j2000_s`.
  """
  @spec try_position_optional_clock_selected_at_j2000_s(t(), String.t(), number(), number()) ::
          {:ok, optional_clock_state() | nil} | {:error, term()}
  def try_position_optional_clock_selected_at_j2000_s(source, satellite_id, t_j2000_s, selection_j2000_s)
      when is_binary(satellite_id) and is_number(t_j2000_s) and is_number(selection_j2000_s) do
    with {:ok, term} <- to_nif_term(source) do
      NifCallback.call(
        NIF.ephemeris_source_try_position_optional_clock_selected_at_j2000_s(
          term,
          satellite_id,
          t_j2000_s / 1.0,
          selection_j2000_s / 1.0
        )
      )
    end
  end
end

defmodule Sidereon.GNSS.EphemerisSource do
  @moduledoc """
  Unified ephemeris-source dispatch and optional-clock position queries across
  all GNSS ephemeris sources exposed by Sidereon (`SP3`, `Broadcast`,
  `PreciseEphemeris`, `Interpolant`, `InterpolantArtifact`,
  `PreciseInterpolantArtifact`, `Staleness.Sp3Selection`,
  `SSR.CorrectedEphemeris`, `SBAS.CorrectedEphemeris`, and
  `SPP.RinexSppSource`).
  """

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.PreciseEphemeris
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.PreciseEphemeris.InterpolantArtifact
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP.RinexSppSource
  alias Sidereon.GNSS.SSR
  alias Sidereon.GNSS.Staleness.Sp3Selection
  alias Sidereon.NIF

  @type optional_clock_state :: %{
          position_m: {float(), float(), float()},
          clock_s: float() | nil,
          degraded: nil | :before_coverage | :after_coverage
        }

  @type t ::
          SP3.t()
          | Broadcast.t()
          | PreciseEphemeris.t()
          | Interpolant.t()
          | InterpolantArtifact.t()
          | Sp3Selection.t()
          | SSR.CorrectedEphemeris.t()
          | SBAS.CorrectedEphemeris.t()
          | RinexSppSource.t()

  @type observable ::
          SP3.t()
          | Broadcast.t()
          | PreciseEphemeris.t()
          | Interpolant.t()
          | InterpolantArtifact.t()
          | Sp3Selection.t()
          | SSR.CorrectedEphemeris.t()
          | SBAS.CorrectedEphemeris.t()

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

  def to_nif_term(%RinexSppSource{ephemeris: ephemeris, broadcast: nil}) do
    with {:ok, inner} <- to_nif_term(ephemeris) do
      {:ok, {:rinex_spp, inner, nil}}
    end
  end

  def to_nif_term(%RinexSppSource{ephemeris: ephemeris, broadcast: %Broadcast{handle: nav}}) when is_reference(nav) do
    with {:ok, inner} <- to_nif_term(ephemeris) do
      {:ok, {:rinex_spp, inner, nav}}
    end
  end

  def to_nif_term(_other), do: {:error, :invalid_source}

  @doc false
  @spec observable_to_nif_term(term()) :: {:ok, term()} | {:error, :invalid_source}
  def observable_to_nif_term(%RinexSppSource{}), do: {:error, :invalid_source}
  def observable_to_nif_term(source), do: to_nif_term(source)

  @doc false
  @spec rinex_spp_to_nif_term(term()) :: {:ok, term()} | {:error, :invalid_source}
  def rinex_spp_to_nif_term(%Broadcast{handle: handle}) when is_reference(handle), do: {:ok, handle}
  def rinex_spp_to_nif_term(%SP3{handle: handle}) when is_reference(handle), do: {:ok, handle}
  def rinex_spp_to_nif_term(%RinexSppSource{} = source), do: to_nif_term(source)
  def rinex_spp_to_nif_term(_other), do: {:error, :invalid_source}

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
      NIF.ephemeris_source_try_position_optional_clock_selected_at_j2000_s(
        term,
        satellite_id,
        t_j2000_s / 1.0,
        selection_j2000_s / 1.0
      )
    end
  end
end

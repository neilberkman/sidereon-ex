defmodule Sidereon.GNSS.PreciseEphemeris.PreciseInterpolantArtifact do
  @moduledoc """
  Canonical precise-interpolant artifact facade.

  This module delegates to `Sidereon.GNSS.PreciseEphemeris.InterpolantArtifact`
  and preserves the capability name used by the Rust, Python, wasm, and C
  bindings.
  """

  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.PreciseEphemeris.InterpolantArtifact
  alias Sidereon.GNSS.PreciseEphemeris.StateBatch
  alias Sidereon.GNSS.PreciseEphemerisSample
  alias Sidereon.GNSS.SP3

  @type t :: InterpolantArtifact.t()
  @type source :: InterpolantArtifact.source()
  @type digest_provenance :: InterpolantArtifact.digest_provenance()

  @doc "Build canonical artifact bytes from an SP3 product, an interpolant, or an opened artifact."
  @spec artifact_bytes(SP3.t() | Interpolant.t() | t(), keyword()) :: {:ok, binary()} | {:error, term()}
  defdelegate artifact_bytes(source), to: InterpolantArtifact
  defdelegate artifact_bytes(source, opts), to: InterpolantArtifact

  @doc "Open precise-interpolant artifact bytes."
  @spec open(binary()) :: {:ok, t()} | {:error, term()}
  defdelegate open(bytes), to: InterpolantArtifact

  @doc "Alias for `open/1`."
  @spec from_bytes(binary()) :: {:ok, t()} | {:error, term()}
  defdelegate from_bytes(bytes), to: InterpolantArtifact

  @doc "Read artifact bytes from disk and open them."
  @spec from_path(String.t()) :: {:ok, t()} | {:error, term()}
  defdelegate from_path(path), to: InterpolantArtifact

  @doc "Open an artifact using a caller-attested checksum."
  @spec from_path_attested(String.t(), non_neg_integer()) :: {:ok, t()} | {:error, term()}
  defdelegate from_path_attested(path, claimed_checksum64), to: InterpolantArtifact

  @doc "Return the artifact checksum."
  @spec checksum(source()) :: {:ok, non_neg_integer()} | {:error, term()}
  defdelegate checksum(source), to: InterpolantArtifact

  @doc "Alias for `checksum/1`."
  @spec checksum64(source()) :: {:ok, non_neg_integer()} | {:error, term()}
  defdelegate checksum64(source), to: InterpolantArtifact

  @doc "Return who computed the checksum carried by this artifact handle."
  @spec digest_provenance(t()) :: digest_provenance()
  defdelegate digest_provenance(artifact), to: InterpolantArtifact

  @doc "Verify the file-level and per-satellite payload checksums."
  @spec verify(t()) :: :ok | {:error, term()}
  defdelegate verify(artifact), to: InterpolantArtifact

  @doc "Whether the artifact reads its file through a memory map."
  @spec memory_mapped?(t()) :: boolean()
  defdelegate memory_mapped?(artifact), to: InterpolantArtifact

  @doc "The epochs of the product in the artifact."
  @spec product_epochs(t()) :: {:ok, [PreciseEphemerisSample.epoch()]} | {:error, term()}
  defdelegate product_epochs(artifact), to: InterpolantArtifact

  @doc "The records of one satellite in the artifact."
  @spec product_records(t(), String.t()) :: {:ok, [Interpolant.product_record()]} | {:error, term()}
  defdelegate product_records(artifact, satellite_id), to: InterpolantArtifact

  @doc "Return the artifact bytes backing an opened handle."
  @spec as_bytes(t()) :: {:ok, binary()} | {:error, term()}
  defdelegate as_bytes(artifact), to: InterpolantArtifact

  @doc "Return the artifact byte length."
  @spec byte_len(t()) :: {:ok, non_neg_integer()} | {:error, term()}
  defdelegate byte_len(artifact), to: InterpolantArtifact

  @doc "Return the source time-scale abbreviation."
  @spec time_scale(t()) :: String.t()
  defdelegate time_scale(artifact), to: InterpolantArtifact

  @doc "Return the position-interpolation gap threshold factor carried by this artifact."
  @spec gap_threshold_factor(t()) :: float()
  defdelegate gap_threshold_factor(artifact), to: InterpolantArtifact

  @doc "Return the satellite ids available in the artifact."
  @spec satellite_ids(t()) :: [String.t()]
  defdelegate satellite_ids(artifact), to: InterpolantArtifact

  @doc "Alias for `satellite_ids/1`."
  @spec satellites(t()) :: [String.t()]
  defdelegate satellites(artifact), to: InterpolantArtifact

  @doc "Evaluate states for parallel satellite and epoch arrays."
  @spec states_at_j2000_s(t(), [String.t()], [number()]) :: {:ok, StateBatch.t()} | {:error, term()}
  defdelegate states_at_j2000_s(artifact, satellites, epochs_j2000_s), to: InterpolantArtifact

  @doc "Evaluate states for many satellites at one shared J2000-second epoch."
  @spec states_at_shared_j2000_s(t(), [String.t()], number()) :: {:ok, StateBatch.t()} | {:error, term()}
  defdelegate states_at_shared_j2000_s(artifact, satellites, epoch_j2000_s), to: InterpolantArtifact

  @doc """
  Evaluate ECEF position in metres and optional clock offset in seconds at
  `t_j2000_s` using the record selected at `selection_j2000_s`.
  """
  @spec try_position_optional_clock_selected_at_j2000_s(t(), String.t(), number(), number()) ::
          {:ok, EphemerisSource.optional_clock_state() | nil} | {:error, term()}
  defdelegate try_position_optional_clock_selected_at_j2000_s(
                artifact,
                sat_id,
                t_j2000_s,
                selection_j2000_s
              ),
              to: InterpolantArtifact

  @doc "Return the underlying interpolant handle."
  @spec to_interpolant(t()) :: Interpolant.t()
  defdelegate to_interpolant(artifact), to: InterpolantArtifact
end

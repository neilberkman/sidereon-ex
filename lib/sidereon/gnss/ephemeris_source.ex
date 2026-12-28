defmodule Sidereon.GNSS.EphemerisSource do
  @moduledoc """
  Unified ephemeris-source dispatch and optional-clock position queries across
  all GNSS ephemeris sources exposed by Sidereon (`SP3`, `Broadcast`,
  `PreciseEphemeris`, `Interpolant`, `InterpolantArtifact`,
  `PreciseInterpolantArtifact`, `Staleness.Sp3Selection`,
  `SSR.CorrectedEphemeris`, `SBAS.CorrectedEphemeris`, `EphemerisSource.Function`,
  `EphemerisSource.WithIonosphere`, and `SPP.RinexSppSource`).
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Core.Types
  alias Sidereon.GNSS.EphemerisSource.Function
  alias Sidereon.GNSS.EphemerisSource.ReferenceState
  alias Sidereon.GNSS.EphemerisSource.WithIonosphere
  alias Sidereon.GNSS.PreciseEphemeris
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.PreciseEphemeris.InterpolantArtifact
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP.RinexSppSource
  alias Sidereon.GNSS.SSR
  alias Sidereon.GNSS.Staleness.Sp3Selection
  alias Sidereon.GNSS.Time
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.NifCallback
  alias Sidereon.Validation.Fields
  alias Sidereon.Validation.Numbers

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

  @doc """
  The group delay in seconds that a single-frequency code solve takes from the clock of
  `satellite_id` at `epoch`, or `nil` where the source has none.

  A navigation product gives the TGD or BGD of the record it selects, also with SSR or SBAS
  corrections around it, and `Sidereon.GNSS.EphemerisSource.Function` the `:group_delay_s` that
  the function returns. A precise product has none. `epoch` is in the time scale of the
  source: a `NaiveDateTime`, or seconds since J2000.
  """
  @spec single_frequency_group_delay_s(t(), String.t(), NaiveDateTime.t() | number()) ::
          {:ok, float() | nil} | {:error, term()}
  def single_frequency_group_delay_s(source, satellite_id, epoch) do
    with {:ok, {group_delay_s, _variance_m2}} <- code_terms(source, satellite_id, epoch, epoch),
         do: {:ok, group_delay_s}
  end

  @doc """
  The variance in square metres of the position and clock of `satellite_id` at `epoch`, which
  a position solve adds to the variance of the pseudorange.

  A navigation product gives the variance of the accuracy its record states, an SSR source
  that of the SSR URA, an SBAS source that of the fast correction, and a precise product that
  of its accuracy codes with the growth away from its records. A source that states no error
  gives `0.0`.

  ## Options

    * `:selection_epoch` - the epoch at which the navigation record is chosen, `epoch` when it
      is not stated. A position solve chooses at the time of reception.
  """
  @spec ephemeris_variance_m2(t(), String.t(), NaiveDateTime.t() | number(), keyword()) ::
          {:ok, float()} | {:error, term()}
  @option_keys [:selection_epoch]
  def ephemeris_variance_m2(source, satellite_id, epoch, opts \\ []) do
    selection = Keyword.get(opts, :selection_epoch, epoch)

    with {:ok, {_group_delay_s, variance_m2}} <- code_terms(source, satellite_id, epoch, selection),
         do: {:ok, variance_m2}
  end

  defp code_terms(source, satellite_id, epoch, selection_epoch) do
    with {:ok, term} <- to_nif_term(source),
         {:ok, satellite_id} <- satellite(satellite_id),
         {:ok, t_j2000_s} <- seconds(epoch, :epoch),
         {:ok, selection_j2000_s} <- seconds(selection_epoch, :selection_epoch) do
      NifCallback.call(NIF.ephemeris_source_code_terms(term, satellite_id, t_j2000_s, selection_j2000_s))
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ephemeris_source_code_terms)
  end

  defp satellite(id) do
    case Types.parse_core_sat_id(id) do
      {:ok, _system, _prn} -> {:ok, id}
      :error -> {:error, {:bad_sat_id, id}}
    end
  end

  defp seconds(%NaiveDateTime{} = epoch, _field), do: Time.epoch_to_j2000_seconds_fractional(epoch)
  defp seconds(value, field), do: Numbers.finite_float(value, on_error: fn _ -> {:invalid_field, field} end)

  @doc """
  Evaluate ECEF position in metres and optional clock offset in seconds for
  `satellite_id` at `t_j2000_s`, using the record selected at
  `selection_j2000_s`.
  """
  @spec try_position_optional_clock_selected_at_j2000_s(t(), String.t(), number(), number()) ::
          {:ok, optional_clock_state() | nil} | {:error, term()}
  def try_position_optional_clock_selected_at_j2000_s(source, satellite_id, t_j2000_s, selection_j2000_s)
      when is_number(t_j2000_s) and is_number(selection_j2000_s) do
    with {:ok, term} <- to_nif_term(source),
         {:ok, satellite_id} <- satellite(satellite_id) do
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

  @typedoc """
  The differences between a source and a reference series, source minus reference.

  `:per_epoch` has one entry for each state of the reference, in its order. A clock
  difference is `nil` unless both clocks are known, and so is `:max_abs_clock_diff_s` where no
  epoch has both.
  """
  @type position_comparison :: %{
          per_epoch: [
            %{
              query_j2000_s: float(),
              interpolated_position_m: {float(), float(), float()},
              reference_position_m: {float(), float(), float()},
              position_diff_m: {float(), float(), float()},
              position_norm_m: float(),
              interpolated_clock_s: float() | nil,
              reference_clock_s: float() | nil,
              clock_diff_s: float() | nil
            }
          ],
          max_position_norm_m: float(),
          rms_position_norm_m: float(),
          max_abs_clock_diff_s: float() | nil
        }

  @doc """
  Compare the positions and clocks that a source gives for one satellite with a series from
  elsewhere, such as another interpolation of the same product.

  `source` is any ephemeris source and `reference` a list of
  `Sidereon.GNSS.EphemerisSource.ReferenceState` structs. An empty list is refused with
  `:empty_reference`. The first epoch at which the source has no state ends the call with its
  error, such as `:epoch_out_of_range` or `{:unknown_satellite, satellite_id}`.

  ## Options

    * `:extrapolate` - `true` also takes a precise product outside the records of the
      satellite. The other sources have no records to leave.

  ## Example

      alias Sidereon.GNSS.EphemerisSource
      alias Sidereon.GNSS.EphemerisSource.ReferenceState

      reference = [%ReferenceState{query_j2000_s: t, position_ecef_m: {x, y, z}}]
      {:ok, comparison} = EphemerisSource.compare_position_series(sp3, "G05", reference)
      comparison.max_position_norm_m
  """
  @spec compare_position_series(t(), String.t(), [ReferenceState.t()], keyword()) ::
          {:ok, position_comparison()} | {:error, term()}
  @option_keys [:extrapolate]
  def compare_position_series(source, satellite_id, reference, opts \\ [])
  def compare_position_series(_source, _satellite_id, [], _opts), do: {:error, :empty_reference}

  def compare_position_series(source, satellite_id, reference, opts) do
    with {:ok, extrapolate} <- CoreDefaults.extrapolate(opts),
         {:ok, term} <- to_nif_term(source),
         {:ok, letter, prn} <- Types.parse_sat_id(satellite_id),
         {:ok, reference} <- reference_terms(reference) do
      NifCallback.call(NIF.compare_position_series(term, {letter, prn}, reference, extrapolate))
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :compare_position_series)
  end

  @reference_fields [query_j2000_s: :float, position_ecef_m: {:tuple, :float, 3}, clock_s: {:optional, :float}]

  defp reference_terms(reference) do
    case Fields.value(reference, {:list, {:struct, ReferenceState, @reference_fields}}) do
      {:ok, states} -> {:ok, Enum.map(states, &{&1.query_j2000_s, &1.position_ecef_m, &1.clock_s})}
      {:error, _field} = refused -> refused
      :error -> {:error, :invalid_reference}
    end
  end
end

defmodule Sidereon.GNSS.PredictionQuality do
  @moduledoc """
  Quality assessment of predicted GNSS orbits and clocks against truth in
  receiver terms (orbit-frame RTN errors, SISRE, receiver-grid range,
  range-rate, code-phase, and Doppler statistics) and continuity between two
  prediction issues.

  Both `predicted` and `truth` (and `earlier` and `later` in
  `prediction_continuity/5`) accept any ephemeris source supported by
  `Sidereon.GNSS.EphemerisSource`.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.PredictionQuality
  alias Sidereon.NIF
  alias Sidereon.NifCallback
  alias Sidereon.OrbitScoring.ErrorStats
  alias Sidereon.OrbitScoring.RtnComponents
  alias Sidereon.OrbitScoring.SisreWeights

  require NifCallback

  @assess_prediction_keys [
    :triad,
    :velocity_half_step_s,
    :sisre_weights,
    :clock_datum,
    :grid,
    :elevation_mask_deg,
    :chip_rate_hz,
    :carrier_hz
  ]

  @type triad :: :inertial | :earth_fixed
  @type clock_datum :: :epoch_system_median | :unadjusted
  @type orbit_regime :: :meo | :igso | :geo
  @type sisre_weight_selection :: :montenbruck2018 | {:fixed, SisreWeights.t()}

  defmodule PredictionQualityError do
    @moduledoc "Typed error returned by `Sidereon.GNSS.PredictionQuality` functions."

    defexception [:kind, :detail, :message]

    @type t :: %__MODULE__{kind: atom(), detail: map(), message: String.t()}
  end

  defmodule PredictionSpan do
    @moduledoc """
    Regularly sampled time span in J2000 seconds (`start, start + step, ...`,
    always ending at `end`).
    """

    alias Sidereon.GNSS.PredictionQuality.PredictionQualityError
    alias Sidereon.NIF

    @enforce_keys [:start_j2000_s, :end_j2000_s, :step_s]
    defstruct [:start_j2000_s, :end_j2000_s, :step_s]

    @type t :: %__MODULE__{
            start_j2000_s: float(),
            end_j2000_s: float(),
            step_s: float()
          }

    @doc "Construct and validate a span from `start_j2000_s` through `end_j2000_s` at `step_s`."
    @spec new(number(), number(), number()) :: {:ok, t()} | {:error, PredictionQualityError.t()}
    def new(start_j2000_s, end_j2000_s, step_s)
        when is_number(start_j2000_s) and is_number(end_j2000_s) and is_number(step_s) do
      case NIF.prediction_span_new(start_j2000_s / 1.0, end_j2000_s / 1.0, step_s / 1.0) do
        {:ok, raw} -> {:ok, struct!(__MODULE__, raw)}
        {:error, %{} = raw} -> {:error, struct!(PredictionQualityError, raw)}
        {:error, _} = err -> err
      end
    end

    @doc "Construct a single-epoch span at `t_j2000_s`."
    @spec instant(number()) :: {:ok, t()} | {:error, PredictionQualityError.t()}
    def instant(t_j2000_s) when is_number(t_j2000_s) do
      case NIF.prediction_span_instant(t_j2000_s / 1.0) do
        {:ok, raw} -> {:ok, struct!(__MODULE__, raw)}
        {:error, %{} = raw} -> {:error, struct!(PredictionQualityError, raw)}
        {:error, _} = err -> err
      end
    end

    @doc "Return the strictly increasing epoch list in J2000 seconds."
    @spec epochs_j2000_s(t()) :: {:ok, [float()]} | {:error, PredictionQualityError.t()}
    def epochs_j2000_s(%__MODULE__{} = span) do
      case NIF.prediction_span_epochs(to_nif(span)) do
        {:ok, epochs} -> {:ok, epochs}
        {:error, %{} = raw} -> {:error, struct!(PredictionQualityError, raw)}
        {:error, _} = err -> err
      end
    end

    @doc false
    def to_nif(%__MODULE__{start_j2000_s: s, end_j2000_s: e, step_s: step}) do
      %{start_j2000_s: s / 1.0, end_j2000_s: e / 1.0, step_s: step / 1.0}
    end
  end

  defmodule ReceiverGrid do
    @moduledoc """
    Earth-fixed receiver grid for line-of-sight range and range-rate statistics.
    """

    alias Sidereon.GNSS.PredictionQuality.PredictionQualityError
    alias Sidereon.NIF

    @derive {Inspect, except: [:handle]}
    @enforce_keys [:handle]
    defstruct [:handle]

    @opaque t :: %__MODULE__{handle: reference()}

    @doc "Return the default equal-area grid (36 latitude bands x 72 longitudes = 2592 receivers)."
    @spec default() :: t()
    def default, do: %__MODULE__{handle: NIF.prediction_receiver_grid_default()}

    @doc "Construct an equal-area WGS84 surface grid of `latitude_bands x longitudes` receivers."
    @spec equal_area(non_neg_integer(), non_neg_integer()) ::
            {:ok, t()} | {:error, PredictionQualityError.t()}
    def equal_area(latitude_bands, longitudes) when is_integer(latitude_bands) and is_integer(longitudes) do
      case NIF.prediction_receiver_grid_equal_area(latitude_bands, longitudes) do
        {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
        {:error, %{} = raw} -> {:error, struct!(PredictionQualityError, raw)}
        {:error, _} = err -> err
      end
    end

    @doc "Construct a grid from explicit Earth-fixed `{x_m, y_m, z_m}` receiver positions."
    @spec from_ecef_m([{number(), number(), number()}]) ::
            {:ok, t()} | {:error, PredictionQualityError.t()}
    def from_ecef_m(positions) when is_list(positions) do
      tuples = Enum.map(positions, fn {x, y, z} -> {x / 1.0, y / 1.0, z / 1.0} end)

      case NIF.prediction_receiver_grid_from_ecef_m(tuples) do
        {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
        {:error, %{} = raw} -> {:error, struct!(PredictionQualityError, raw)}
        {:error, _} = err -> err
      end
    end

    @doc "Return the number of receivers in the grid."
    @spec receiver_count(t()) :: pos_integer()
    def receiver_count(%__MODULE__{handle: handle}), do: NIF.prediction_receiver_grid_count(handle)

    @doc "Return the Earth-fixed `{x_m, y_m, z_m}` receiver positions in grid order."
    @spec positions_ecef_m(t()) :: [{float(), float(), float()}]
    def positions_ecef_m(%__MODULE__{handle: handle}), do: NIF.prediction_receiver_grid_positions_ecef_m(handle)
  end

  defmodule PredictionQualityOptions do
    @moduledoc "Options controlling `assess_prediction/5` and `prediction_continuity/5`."

    alias Sidereon.GNSS.PredictionQuality.ReceiverGrid
    alias Sidereon.NIF

    @enforce_keys [
      :triad,
      :velocity_half_step_s,
      :sisre_weights,
      :clock_datum,
      :grid,
      :elevation_mask_deg,
      :chip_rate_hz,
      :carrier_hz
    ]
    defstruct [
      :triad,
      :velocity_half_step_s,
      :sisre_weights,
      :clock_datum,
      :grid,
      :elevation_mask_deg,
      :chip_rate_hz,
      :carrier_hz
    ]

    @type t :: %__MODULE__{
            triad: PredictionQuality.triad(),
            velocity_half_step_s: float(),
            sisre_weights: PredictionQuality.sisre_weight_selection(),
            clock_datum: PredictionQuality.clock_datum(),
            grid: ReceiverGrid.t(),
            elevation_mask_deg: float(),
            chip_rate_hz: float(),
            carrier_hz: float()
          }

    @doc "Return the core default `PredictionQualityOptions`."
    @spec default() :: t()
    def default do
      raw = NIF.prediction_quality_options_default()
      struct!(__MODULE__, %{raw | grid: %ReceiverGrid{handle: raw.grid}})
    end
  end

  defmodule LineOfSightErrorStats do
    @moduledoc "Line-of-sight range, range-rate, code-phase, and Doppler statistics over visible receivers."

    @enforce_keys [
      :count,
      :range_max_abs_m,
      :range_rms_m,
      :range_rate_max_abs_m_s,
      :range_rate_rms_m_s,
      :code_phase_max_abs_chips,
      :code_phase_rms_chips,
      :doppler_max_abs_hz,
      :doppler_rms_hz
    ]
    defstruct [
      :count,
      :range_max_abs_m,
      :range_rms_m,
      :range_rate_max_abs_m_s,
      :range_rate_rms_m_s,
      :code_phase_max_abs_chips,
      :code_phase_rms_chips,
      :doppler_max_abs_hz,
      :doppler_rms_hz
    ]

    @type t :: %__MODULE__{
            count: non_neg_integer(),
            range_max_abs_m: float(),
            range_rms_m: float(),
            range_rate_max_abs_m_s: float(),
            range_rate_rms_m_s: float(),
            code_phase_max_abs_chips: float(),
            code_phase_rms_chips: float(),
            doppler_max_abs_hz: float(),
            doppler_rms_hz: float()
          }
  end

  defmodule PredictionEpochQuality do
    @moduledoc "Orbit, clock, SISRE, and line-of-sight differences for one satellite at one epoch."

    @enforce_keys [:epoch_index, :t_j2000_s, :components, :orbit_3d_m, :sisre_orbit_m]
    defstruct [
      :epoch_index,
      :t_j2000_s,
      :components,
      :orbit_3d_m,
      :clock_m,
      :clock_rate_m_s,
      :sisre_orbit_m,
      :sisre_m,
      :line_of_sight_orbit,
      :line_of_sight
    ]

    @type t :: %__MODULE__{
            epoch_index: non_neg_integer(),
            t_j2000_s: float(),
            components: RtnComponents.t(),
            orbit_3d_m: float(),
            clock_m: float() | nil,
            clock_rate_m_s: float() | nil,
            sisre_orbit_m: float(),
            sisre_m: float() | nil,
            line_of_sight_orbit: LineOfSightErrorStats.t() | nil,
            line_of_sight: LineOfSightErrorStats.t() | nil
          }
  end

  defmodule PredictionCoverage do
    @moduledoc "Epoch coverage breakdown for one assessed satellite."

    @enforce_keys [:epochs, :scored, :clocked, :truth_missing, :predicted_missing]
    defstruct [:epochs, :scored, :clocked, :truth_missing, :predicted_missing]

    @type t :: %__MODULE__{
            epochs: non_neg_integer(),
            scored: non_neg_integer(),
            clocked: non_neg_integer(),
            truth_missing: non_neg_integer(),
            predicted_missing: non_neg_integer()
          }
  end

  defmodule SatellitePredictionQuality do
    @moduledoc "Prediction quality summary and per-epoch series for one satellite."

    @enforce_keys [:satellite, :epochs, :coverage]
    defstruct [
      :satellite,
      :orbit_regime,
      :sisre_weights,
      :epochs,
      :radial,
      :transverse,
      :normal,
      :orbit_3d,
      :sisre_orbit,
      :clock,
      :sisre,
      :line_of_sight_orbit,
      :line_of_sight,
      :coverage
    ]

    @type t :: %__MODULE__{
            satellite: String.t(),
            orbit_regime: PredictionQuality.orbit_regime() | nil,
            sisre_weights: SisreWeights.t() | nil,
            epochs: [PredictionEpochQuality.t()],
            radial: ErrorStats.t() | nil,
            transverse: ErrorStats.t() | nil,
            normal: ErrorStats.t() | nil,
            orbit_3d: ErrorStats.t() | nil,
            sisre_orbit: ErrorStats.t() | nil,
            clock: ErrorStats.t() | nil,
            sisre: ErrorStats.t() | nil,
            line_of_sight_orbit: LineOfSightErrorStats.t() | nil,
            line_of_sight: LineOfSightErrorStats.t() | nil,
            coverage: PredictionCoverage.t()
          }
  end

  defmodule PredictionQualityReport do
    @moduledoc "Result of `Sidereon.GNSS.PredictionQuality.assess_prediction/5`."

    @enforce_keys [:epochs_j2000_s, :per_satellite]
    defstruct [:epochs_j2000_s, :per_satellite]

    @type t :: %__MODULE__{
            epochs_j2000_s: [float()],
            per_satellite: [SatellitePredictionQuality.t()]
          }
  end

  defmodule PredictionContinuity do
    @moduledoc "Largest orbit, clock, and line-of-sight differences between two predictions over their overlap."

    @enforce_keys [:satellite, :overlap_epochs]
    defstruct [
      :satellite,
      :overlap_epochs,
      :overlap_start_j2000_s,
      :overlap_end_j2000_s,
      :orbit_3d_max_m,
      :clock_max_abs_m,
      :line_of_sight_orbit,
      :line_of_sight
    ]

    @type t :: %__MODULE__{
            satellite: String.t(),
            overlap_epochs: non_neg_integer(),
            overlap_start_j2000_s: float() | nil,
            overlap_end_j2000_s: float() | nil,
            orbit_3d_max_m: float() | nil,
            clock_max_abs_m: float() | nil,
            line_of_sight_orbit: LineOfSightErrorStats.t() | nil,
            line_of_sight: LineOfSightErrorStats.t() | nil
          }
  end

  defmodule PredictionContinuityReport do
    @moduledoc "Result of `Sidereon.GNSS.PredictionQuality.prediction_continuity/5`."

    @enforce_keys [:epochs_j2000_s, :per_satellite]
    defstruct [:epochs_j2000_s, :per_satellite]

    @type t :: %__MODULE__{
            epochs_j2000_s: [float()],
            per_satellite: [PredictionContinuity.t()]
          }
  end

  # ── Constants ───────────────────────────────────────────────────────────────

  @doc "Maximum number of epochs a `PredictionSpan` accepts."
  @spec max_span_epochs() :: pos_integer()
  def max_span_epochs, do: NIF.prediction_quality_max_span_epochs()

  @doc "Latitude bands of the default `ReceiverGrid`."
  @spec default_grid_latitude_bands() :: pos_integer()
  def default_grid_latitude_bands, do: NIF.prediction_quality_default_grid_latitude_bands()

  @doc "Longitudes per latitude band of the default `ReceiverGrid`."
  @spec default_grid_longitudes() :: pos_integer()
  def default_grid_longitudes, do: NIF.prediction_quality_default_grid_longitudes()

  @doc "Maximum number of receivers a `ReceiverGrid` accepts."
  @spec max_grid_receivers() :: pos_integer()
  def max_grid_receivers, do: NIF.prediction_quality_max_grid_receivers()

  # ── Assessment and continuity ───────────────────────────────────────────────

  @doc """
  Assess `predicted` against `truth` for `satellites` over `span`.
  """
  @spec assess_prediction(
          EphemerisSource.t(),
          EphemerisSource.t(),
          [String.t()],
          PredictionSpan.t(),
          PredictionQualityOptions.t() | keyword()
        ) :: {:ok, PredictionQualityReport.t()} | {:error, PredictionQualityError.t() | term()}
  @option_keys {@assess_prediction_keys, other: true}
  def assess_prediction(
        predicted,
        truth,
        satellites,
        %PredictionSpan{} = span,
        options \\ PredictionQualityOptions.default()
      )
      when is_list(satellites) do
    with {:ok, pred_term} <- EphemerisSource.to_nif_term(predicted),
         {:ok, truth_term} <- EphemerisSource.to_nif_term(truth) do
      opts = encode_options(options)

      case NifCallback.call(
             NIF.prediction_quality_assess(pred_term, truth_term, satellites, PredictionSpan.to_nif(span), opts)
           ) do
        {:ok, raw} -> {:ok, decode_report(raw)}
        {:error, %{} = raw} -> {:error, struct!(PredictionQualityError, raw)}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Measure orbit, clock, and line-of-sight continuity between two predictions
  (`earlier` and `later`) for `satellites` over `span`.
  """
  @spec prediction_continuity(
          EphemerisSource.t(),
          EphemerisSource.t(),
          [String.t()],
          PredictionSpan.t(),
          PredictionQualityOptions.t() | keyword()
        ) :: {:ok, PredictionContinuityReport.t()} | {:error, PredictionQualityError.t() | term()}
  @option_keys {@assess_prediction_keys, other: true}
  def prediction_continuity(
        earlier,
        later,
        satellites,
        %PredictionSpan{} = span,
        options \\ PredictionQualityOptions.default()
      )
      when is_list(satellites) do
    with {:ok, earlier_term} <- EphemerisSource.to_nif_term(earlier),
         {:ok, later_term} <- EphemerisSource.to_nif_term(later) do
      opts = encode_options(options)

      case NifCallback.call(
             NIF.prediction_quality_continuity(earlier_term, later_term, satellites, PredictionSpan.to_nif(span), opts)
           ) do
        {:ok, raw} -> {:ok, decode_continuity_report(raw)}
        {:error, %{} = raw} -> {:error, struct!(PredictionQualityError, raw)}
        {:error, _} = err -> err
      end
    end
  end

  # ── Internal codecs ─────────────────────────────────────────────────────────

  defp encode_options(%PredictionQualityOptions{} = opts) do
    sisre_weights =
      case opts.sisre_weights do
        :montenbruck2018 ->
          :montenbruck2018

        :montenbruck_2018 ->
          :montenbruck2018

        {:fixed, %SisreWeights{radial: r, transverse_normal_squared: tn2}} ->
          {:fixed, %{radial: r / 1.0, transverse_normal_squared: tn2 / 1.0}}

        {:fixed, %{radial: r, transverse_normal_squared: tn2}} ->
          {:fixed, %{radial: r / 1.0, transverse_normal_squared: tn2 / 1.0}}
      end

    %{
      triad: opts.triad,
      velocity_half_step_s: opts.velocity_half_step_s / 1.0,
      sisre_weights: sisre_weights,
      clock_datum: opts.clock_datum,
      grid: opts.grid.handle,
      elevation_mask_deg: opts.elevation_mask_deg / 1.0,
      chip_rate_hz: opts.chip_rate_hz / 1.0,
      carrier_hz: opts.carrier_hz / 1.0
    }
  end

  defp encode_options(opts) when is_list(opts) do
    PredictionQualityOptions.default() |> struct!(opts) |> encode_options()
  end

  defp opt_struct(nil, _mod), do: nil
  defp opt_struct(%{} = map, mod), do: struct!(mod, map)

  defp decode_epoch(%{} = raw) do
    %PredictionEpochQuality{
      epoch_index: raw.epoch_index,
      t_j2000_s: raw.t_j2000_s,
      components: struct!(RtnComponents, raw.components),
      orbit_3d_m: raw.orbit_3d_m,
      clock_m: raw.clock_m,
      clock_rate_m_s: raw.clock_rate_m_s,
      sisre_orbit_m: raw.sisre_orbit_m,
      sisre_m: raw.sisre_m,
      line_of_sight_orbit: opt_struct(raw.line_of_sight_orbit, LineOfSightErrorStats),
      line_of_sight: opt_struct(raw.line_of_sight, LineOfSightErrorStats)
    }
  end

  defp decode_satellite(%{} = raw) do
    %SatellitePredictionQuality{
      satellite: raw.satellite,
      orbit_regime: raw.orbit_regime,
      sisre_weights: opt_struct(raw.sisre_weights, SisreWeights),
      epochs: Enum.map(raw.epochs, &decode_epoch/1),
      radial: opt_struct(raw.radial, ErrorStats),
      transverse: opt_struct(raw.transverse, ErrorStats),
      normal: opt_struct(raw.normal, ErrorStats),
      orbit_3d: opt_struct(raw.orbit_3d, ErrorStats),
      sisre_orbit: opt_struct(raw.sisre_orbit, ErrorStats),
      clock: opt_struct(raw.clock, ErrorStats),
      sisre: opt_struct(raw.sisre, ErrorStats),
      line_of_sight_orbit: opt_struct(raw.line_of_sight_orbit, LineOfSightErrorStats),
      line_of_sight: opt_struct(raw.line_of_sight, LineOfSightErrorStats),
      coverage: struct!(PredictionCoverage, raw.coverage)
    }
  end

  defp decode_report(%{epochs_j2000_s: epochs, per_satellite: per_satellite}) do
    %PredictionQualityReport{
      epochs_j2000_s: epochs,
      per_satellite: Enum.map(per_satellite, &decode_satellite/1)
    }
  end

  defp decode_continuity(%{} = raw) do
    %PredictionContinuity{
      satellite: raw.satellite,
      overlap_epochs: raw.overlap_epochs,
      overlap_start_j2000_s: raw.overlap_start_j2000_s,
      overlap_end_j2000_s: raw.overlap_end_j2000_s,
      orbit_3d_max_m: raw.orbit_3d_max_m,
      clock_max_abs_m: raw.clock_max_abs_m,
      line_of_sight_orbit: opt_struct(raw.line_of_sight_orbit, LineOfSightErrorStats),
      line_of_sight: opt_struct(raw.line_of_sight, LineOfSightErrorStats)
    }
  end

  defp decode_continuity_report(%{epochs_j2000_s: epochs, per_satellite: per_satellite}) do
    %PredictionContinuityReport{
      epochs_j2000_s: epochs,
      per_satellite: Enum.map(per_satellite, &decode_continuity/1)
    }
  end
end

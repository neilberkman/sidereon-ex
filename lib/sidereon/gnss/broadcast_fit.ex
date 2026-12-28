defmodule Sidereon.GNSS.BroadcastFit do
  @moduledoc """
  Fit GPS LNAV and CNAV broadcast ephemeris and clock parameter sets to any
  exposed ephemeris source, quantize broadcast records onto their IS-GPS-200
  scale-factor grids, and measure broadcast record fit accuracy.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Broadcast.DetailedRecord
  alias Sidereon.GNSS.Broadcast.WeekTow
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.NIF
  alias Sidereon.NifCallback

  require NifCallback

  @fit_broadcast_ephemeris_keys [:message, :fit_interval_s, :sample_step_s, :ftol, :xtol, :gtol, :max_nfev, :subproblem]

  @type message :: :gps_lnav | :gps_cnav

  defmodule BroadcastFitMessage do
    @moduledoc """
    GPS navigation message family for broadcast ephemeris fitting
    (`:gps_lnav` or `:gps_cnav`).
    """

    alias Sidereon.NIF

    @type t :: :gps_lnav | :gps_cnav

    @doc "Nominal curve fit interval in seconds (14_400 s for LNAV, 10_800 s for CNAV)."
    @spec nominal_fit_interval_s(t()) :: float()
    def nominal_fit_interval_s(message) when message in [:gps_lnav, :gps_cnav] do
      NIF.broadcast_fit_message_nominal_fit_interval_s(message)
    end

    @doc "Reference time scale factor in seconds (16 s for LNAV, 300 s for CNAV)."
    @spec reference_time_step_s(t()) :: float()
    def reference_time_step_s(message) when message in [:gps_lnav, :gps_cnav] do
      NIF.broadcast_fit_message_reference_time_step_s(message)
    end
  end

  defmodule BroadcastFitOptions do
    @moduledoc """
    Configuration for `Sidereon.GNSS.BroadcastFit.fit_broadcast_ephemeris/4`.

    `subproblem` is the trust-region step, `:minpack_lmpar` (default) or `:scipy`. The
    minimum is the same, the last digits differ.
    """

    alias Sidereon.NIF

    @enforce_keys [:message, :fit_interval_s, :sample_step_s, :ftol, :xtol, :gtol, :max_nfev]
    defstruct [:message, :fit_interval_s, :sample_step_s, :ftol, :xtol, :gtol, :max_nfev, :subproblem]

    @type t :: %__MODULE__{
            message: :gps_lnav | :gps_cnav,
            fit_interval_s: float(),
            sample_step_s: float(),
            ftol: float(),
            xtol: float(),
            gtol: float(),
            max_nfev: non_neg_integer(),
            subproblem: :minpack_lmpar | :scipy | nil
          }

    @doc "Return the default options for a GPS LNAV fit (4 hours sampled every 300 s)."
    @spec default() :: t()
    def default, do: for_message(:gps_lnav)

    @doc "Return the default options for `:gps_lnav` or `:gps_cnav`."
    @spec for_message(:gps_lnav | :gps_cnav) :: t()
    def for_message(message) when message in [:gps_lnav, :gps_cnav] do
      struct!(__MODULE__, NIF.broadcast_fit_options_for_message(message))
    end
  end

  defmodule BroadcastFitAccuracy do
    @moduledoc "Position, clock, and SISRE differences of a broadcast record against a source over fit samples."

    @enforce_keys [
      :position_max_m,
      :position_rms_m,
      :orbit_ure_max_m,
      :orbit_ure_rms_m,
      :clock_max_m,
      :clock_rms_m,
      :ure_max_m,
      :ure_rms_m
    ]
    defstruct [
      :position_max_m,
      :position_rms_m,
      :orbit_ure_max_m,
      :orbit_ure_rms_m,
      :clock_max_m,
      :clock_rms_m,
      :ure_max_m,
      :ure_rms_m
    ]

    @type t :: %__MODULE__{
            position_max_m: float(),
            position_rms_m: float(),
            orbit_ure_max_m: float(),
            orbit_ure_rms_m: float(),
            clock_max_m: float(),
            clock_rms_m: float(),
            ure_max_m: float(),
            ure_rms_m: float()
          }
  end

  defmodule BroadcastFitSolution do
    @moduledoc "A fitted or quantized broadcast record paired with its accuracy over the fit samples."

    @enforce_keys [:record, :accuracy]
    defstruct [:record, :accuracy]

    @type t :: %__MODULE__{
            record: DetailedRecord.t(),
            accuracy: BroadcastFitAccuracy.t()
          }
  end

  defmodule BroadcastFit do
    @moduledoc "Full result of `Sidereon.GNSS.BroadcastFit.fit_broadcast_ephemeris/4`."

    @enforce_keys [:float, :quantized, :sample_count, :status, :nfev, :njev, :cost, :optimality]
    defstruct [:float, :quantized, :sample_count, :status, :nfev, :njev, :cost, :optimality]

    @type t :: %__MODULE__{
            float: BroadcastFitSolution.t(),
            quantized: BroadcastFitSolution.t(),
            sample_count: non_neg_integer(),
            status: integer(),
            nfev: non_neg_integer(),
            njev: non_neg_integer(),
            cost: float(),
            optimality: float()
          }
  end

  defmodule BroadcastQuantizeError do
    @moduledoc "Typed error returned when a broadcast record has no IS-GPS-200 representation."

    defexception [:kind, :detail, :message]

    @type t :: %__MODULE__{kind: atom(), detail: map(), message: String.t()}
  end

  defmodule BroadcastFitError do
    @moduledoc "Typed error returned by `fit_broadcast_ephemeris/4` or `broadcast_record_fit_accuracy/3`."

    defexception [:kind, :detail, :message]

    @type t :: %__MODULE__{kind: atom(), detail: map(), message: String.t()}
  end

  @doc "Semi-major axis reference `A_ref` for CNAV `delta_A`, in metres (IS-GPS-200 Table 30-I)."
  @spec gps_cnav_a_ref_m() :: float()
  def gps_cnav_a_ref_m, do: NIF.broadcast_fit_gps_cnav_a_ref_m()

  @doc "Rate of right ascension reference `Omega_dot_ref` for CNAV, in semicircles/s (IS-GPS-200 Table 30-I)."
  @spec gps_cnav_omega_dot_ref_semicircles_s() :: float()
  def gps_cnav_omega_dot_ref_semicircles_s, do: NIF.broadcast_fit_gps_cnav_omega_dot_ref_semicircles_s()

  @doc """
  Fit a GPS LNAV or CNAV broadcast ephemeris and clock parameter set to `source`
  centred on `toe`.

  `source` may be any ephemeris source supported by `Sidereon.GNSS.EphemerisSource`
  (SP3, Broadcast, PreciseEphemeris, Interpolant, InterpolantArtifact,
  PreciseInterpolantArtifact, SSR.CorrectedEphemeris, SBAS.CorrectedEphemeris,
  or SPP.RinexSppSource).
  """
  @spec fit_broadcast_ephemeris(
          EphemerisSource.t(),
          String.t(),
          WeekTow.t(),
          BroadcastFitOptions.t() | keyword()
        ) :: {:ok, BroadcastFit.t()} | {:error, BroadcastFitError.t() | term()}
  @option_keys {@fit_broadcast_ephemeris_keys, other: true}
  def fit_broadcast_ephemeris(source, satellite_id, %WeekTow{} = toe, options \\ BroadcastFitOptions.default())
      when is_binary(satellite_id) do
    with {:ok, source_term} <- EphemerisSource.to_nif_term(source),
         {:ok, opts} <- encode_options(options) do
      toe_term = %{system: toe.system, week: toe.week, tow_s: toe.tow_s / 1.0}

      case NifCallback.call(NIF.broadcast_fit_ephemeris(source_term, satellite_id, toe_term, opts)) do
        {:ok, raw} -> {:ok, decode_fit(raw)}
        {:error, %{} = raw} -> {:error, decode_fit_error(raw)}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Measure the position, clock, and SISRE differences of a GPS LNAV or CNAV
  `Sidereon.GNSS.Broadcast.DetailedRecord` against `source` over the fit
  samples centred on the record's `toe`.
  """
  @spec broadcast_record_fit_accuracy(
          EphemerisSource.t(),
          DetailedRecord.t(),
          BroadcastFitOptions.t() | keyword()
        ) :: {:ok, BroadcastFitAccuracy.t()} | {:error, BroadcastFitError.t() | term()}
  @option_keys {@fit_broadcast_ephemeris_keys, other: true}
  def broadcast_record_fit_accuracy(source, %DetailedRecord{} = record, options \\ BroadcastFitOptions.default()) do
    with {:ok, source_term} <- EphemerisSource.to_nif_term(source),
         {:ok, opts} <- encode_options(options) do
      record_term = Broadcast.encode_detailed_record(record)

      case NifCallback.call(NIF.broadcast_fit_record_accuracy(source_term, record_term, opts)) do
        {:ok, raw} -> {:ok, struct!(BroadcastFitAccuracy, raw)}
        {:error, %{} = raw} -> {:error, decode_fit_error(raw)}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Quantize every ephemeris and clock field of a GPS LNAV or CNAV
  `DetailedRecord` to the nearest multiple of its IS-GPS-200 scale factor.
  """
  @spec quantize_broadcast_record(DetailedRecord.t()) ::
          {:ok, DetailedRecord.t()} | {:error, BroadcastQuantizeError.t()}
  def quantize_broadcast_record(%DetailedRecord{} = record) do
    record_term = Broadcast.encode_detailed_record(record)

    case NIF.broadcast_fit_quantize_record(record_term) do
      {:ok, raw} -> {:ok, Broadcast.decode_detailed_record(raw)}
      {:error, %{} = detail} -> {:error, struct!(BroadcastQuantizeError, detail)}
      {:error, _} = err -> err
    end
  end

  # ── Internal codecs ─────────────────────────────────────────────────────────

  defp encode_options(%BroadcastFitOptions{} = opts) do
    with {:ok, subproblem} <- CoreDefaults.subproblem(opts), do: {:ok, encode_options(opts, subproblem)}
  end

  defp encode_options(opts) when is_list(opts) do
    message = Keyword.get(opts, :message, :gps_lnav)
    base = BroadcastFitOptions.for_message(message)
    encode_options(struct!(base, opts))
  end

  defp encode_options(opts, subproblem) do
    %{
      message: opts.message,
      fit_interval_s: opts.fit_interval_s / 1.0,
      sample_step_s: opts.sample_step_s / 1.0,
      ftol: opts.ftol / 1.0,
      xtol: opts.xtol / 1.0,
      gtol: opts.gtol / 1.0,
      max_nfev: opts.max_nfev,
      subproblem: subproblem
    }
  end

  defp decode_solution(%{record: record, accuracy: accuracy}) do
    %BroadcastFitSolution{
      record: Broadcast.decode_detailed_record(record),
      accuracy: struct!(BroadcastFitAccuracy, accuracy)
    }
  end

  defp decode_fit(%{} = raw) do
    %BroadcastFit{
      float: decode_solution(raw.float),
      quantized: decode_solution(raw.quantized),
      sample_count: raw.sample_count,
      status: raw.status,
      nfev: raw.nfev,
      njev: raw.njev,
      cost: raw.cost,
      optimality: raw.optimality
    }
  end

  defp decode_fit_error(%{kind: :did_not_converge, detail: %{result: result} = detail, message: message}) do
    %BroadcastFitError{
      kind: :did_not_converge,
      detail: %{detail | result: decode_fit(result)},
      message: message
    }
  end

  defp decode_fit_error(%{
         kind: :not_representable,
         detail: %{source: source, float: float_sol} = detail,
         message: message
       }) do
    %BroadcastFitError{
      kind: :not_representable,
      detail: %{
        detail
        | source: struct!(BroadcastQuantizeError, source),
          float: decode_solution(float_sol)
      },
      message: message
    }
  end

  defp decode_fit_error(%{} = raw), do: struct!(BroadcastFitError, raw)
end

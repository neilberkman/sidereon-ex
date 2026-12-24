defmodule Sidereon.OrbitDetermination do
  @moduledoc """
  Precise orbit fitting and residual ledgers.

  Positions supplied through SP3 or precise ephemeris samples are ECEF metres.
  Fitted initial states are GCRS kilometres and kilometres per second.

  When a fit needs Earth orientation and the options give no
  `:propagation_context`, the built-in provider takes the UT1 policy of the call:
  the mode given to the `_with_validity` functions, and `:strict` in the others. A
  provider given by the caller keeps its own policy, and a policy that differs from
  the request is refused with `:ut1_validity_mismatch`.
  """

  alias __MODULE__.OrbitArcSpan
  alias __MODULE__.OrbitFitCovariance
  alias __MODULE__.OrbitFitEstimator
  alias __MODULE__.OrbitFitOptions
  alias __MODULE__.OrbitFitReport
  alias __MODULE__.OrbitFitSolution
  alias __MODULE__.OrbitResidualLedger
  alias __MODULE__.OrbitResidualStats
  alias __MODULE__.OrientedPreciseEphemerisStateSample
  alias Sidereon.CoreDefaults
  alias Sidereon.Drag
  alias Sidereon.GeometryQuality.Thresholds
  alias Sidereon.GNSS.PreciseEphemerisSample
  alias Sidereon.GNSS.PreciseEphemerisStateSample
  alias Sidereon.GNSS.SP3
  alias Sidereon.Iers2010EarthOrientationProvider
  alias Sidereon.Iers2010EarthOrientationProvider.EarthOrientationHandle
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Propagator
  alias Sidereon.Propagator.Analytic
  alias Sidereon.Propagator.IntegratorOptions
  alias Sidereon.Propagator.PropagationContext
  alias Sidereon.SpaceWeather
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.OptionKeys

  defmodule OrbitFitCovariance do
    @moduledoc "Fitted state covariance or an unbounded marker."

    @enforce_keys [:kind]
    defstruct [:kind, :matrix]

    @type t :: %__MODULE__{kind: :estimated | :unbounded, matrix: [[float()]] | nil}
  end

  defmodule OrbitFitSolution do
    @moduledoc "Initial-state orbit fit for one satellite."

    @enforce_keys [
      :satellite,
      :initial_state,
      :covariance,
      :geometry_quality,
      :seed_rms_3d_m,
      :fit_rms_3d_m,
      :iterations
    ]
    defstruct [
      :satellite,
      :initial_state,
      :covariance,
      :geometry_quality,
      :seed_rms_3d_m,
      :fit_rms_3d_m,
      :iterations
    ]

    @type t :: %__MODULE__{
            satellite: String.t(),
            initial_state: map(),
            covariance: OrbitFitCovariance.t(),
            geometry_quality: map(),
            seed_rms_3d_m: float(),
            fit_rms_3d_m: float(),
            iterations: non_neg_integer()
          }
  end

  defmodule OrbitArcSpan do
    @moduledoc """
    Typed struct view of the arc-span map carried on `OrbitResidualLedger.arc_span`.
    """

    @enforce_keys [:time_scale, :start_j2000_s, :end_j2000_s, :duration_s]
    defstruct [:time_scale, :start_j2000_s, :end_j2000_s, :duration_s]

    @type t :: %__MODULE__{
            time_scale: String.t(),
            start_j2000_s: float(),
            end_j2000_s: float(),
            duration_s: float()
          }

    @doc "Convert an `OrbitResidualLedger.arc_span` map into an `OrbitArcSpan` struct."
    @spec from_map(map()) :: t()
    def from_map(%__MODULE__{} = span), do: span

    def from_map(%{
          time_scale: time_scale,
          start_j2000_s: start_j2000_s,
          end_j2000_s: end_j2000_s,
          duration_s: duration_s
        }) do
      %__MODULE__{
        time_scale: time_scale,
        start_j2000_s: start_j2000_s,
        end_j2000_s: end_j2000_s,
        duration_s: duration_s
      }
    end

    @doc "Convert an `OrbitArcSpan` struct back to a plain map."
    @spec to_map(t()) :: map()
    def to_map(%__MODULE__{} = span), do: Map.from_struct(span)
  end

  defmodule OrbitResidualStats do
    @moduledoc "RTN residual RMS summary."

    @enforce_keys [:radial_rms_m, :along_rms_m, :cross_rms_m, :rms_3d_m, :n, :low_sample_count]
    defstruct [:radial_rms_m, :along_rms_m, :cross_rms_m, :rms_3d_m, :n, :low_sample_count]

    @type t :: %__MODULE__{
            radial_rms_m: float(),
            along_rms_m: float(),
            cross_rms_m: float(),
            rms_3d_m: float(),
            n: non_neg_integer(),
            low_sample_count: boolean()
          }
  end

  defmodule OrbitResidualLedger do
    @moduledoc "Residual summary grouped by satellite and constellation."

    @enforce_keys [:per_sat, :per_constellation, :arc_span]
    defstruct [:per_sat, :per_constellation, :arc_span]

    @type t :: %__MODULE__{
            per_sat: %{String.t() => OrbitResidualStats.t()},
            per_constellation: %{String.t() => OrbitResidualStats.t()},
            arc_span: map()
          }
  end

  defmodule OrientedPreciseEphemerisStateSample do
    @moduledoc """
    One ECEF SP3 state sample paired with the evaluated Earth orientation for
    that epoch.
    """

    @enforce_keys [:sample, :orientation]
    defstruct [:sample, :orientation]

    @type t :: %__MODULE__{
            sample: PreciseEphemerisStateSample.t(),
            orientation: EarthOrientationHandle.t()
          }

    @doc "Pair an SP3 ECEF state sample with its evaluated Earth orientation handle."
    @spec new(PreciseEphemerisStateSample.t(), EarthOrientationHandle.t()) :: t()
    def new(%PreciseEphemerisStateSample{} = sample, %EarthOrientationHandle{} = orientation) do
      %__MODULE__{sample: sample, orientation: orientation}
    end
  end

  defmodule OrbitFitEstimator do
    @moduledoc """
    Least-squares estimator selection for state-only precise-orbit fits.

    Use `:auto` (the default, trying normalized QR and recovering via trust region),
    `:normalized_qr`, or `:trust_region`.
    """
    alias Sidereon.NIF

    @type t :: :auto | :normalized_qr | :trust_region

    @doc "Return the core default state-only orbit fit estimator."
    @spec default() :: t()
    def default, do: NIF.orbit_fit_state_estimator_default()

    @doc "Try normalized QR and fall back to trust region when QR fails."
    @spec auto() :: :auto
    def auto, do: :auto

    @doc "Run Orekit's normalized Gauss–Newton QR estimator without trust-region fallback."
    @spec normalized_qr() :: :normalized_qr
    def normalized_qr, do: :normalized_qr

    @doc "Run the damped finite-difference trust-region estimator."
    @spec trust_region() :: :trust_region
    def trust_region, do: :trust_region
  end

  defmodule OrbitFitOptions do
    @moduledoc """
    Options controlling a state-only precise-orbit fit.

    Pass either `%OrbitFitOptions{}` or a keyword list to the fit functions in
    `Sidereon.OrbitDetermination`.

    `integrator_options` takes an `IntegratorOptions` struct, which states every
    setting, or a keyword list with the settings to change. `abs_tol` and
    `rel_tol` set the tolerance of that name in either. A `nil` value and a
    setting not stated keep the default of `sidereon-core`: `1.0e-9` for
    `abs_tol`, `1.0e-12` for `rel_tol`, `500` for `max_nfev` and `3` for
    `min_ledger_samples`. DP853, which runs where no integrator is stated, derives
    its relative tolerances from `abs_tol` and selects its first step itself. With
    it a stated `rel_tol` or `initial_step` other than the default is refused, and
    with RK4 a stated `abs_tol`, `rel_tol`, `min_step` or `max_step`.

    `integrator: :dp54` selects Dormand–Prince 5(4) and `integrator: :rk4`
    selects RK4, unless `integrator_options` name a method. With neither, the
    estimator selects its own default.
    """

    alias Sidereon.Drag
    alias Sidereon.Iers2010EarthOrientationProvider
    alias Sidereon.OrbitDetermination.OrbitFitEstimator
    alias Sidereon.SpaceWeather

    @type linear_solve :: :owned_gaussian_first_tie | :nalgebra_lu

    defstruct estimator: :auto,
              linear_solve: nil,
              forces: [:earth_phase_a],
              abs_tol: nil,
              rel_tol: nil,
              max_nfev: nil,
              min_ledger_samples: nil,
              integrator: nil,
              integrator_options: nil,
              gtol: nil,
              ftol: nil,
              xtol: nil,
              geometry_thresholds: nil,
              drag: nil,
              space_weather: nil,
              space_weather_policy: nil,
              propagation_context: nil,
              orientation_provider: nil

    @type t :: %__MODULE__{
            estimator: OrbitFitEstimator.t(),
            linear_solve: linear_solve() | nil,
            forces: [atom() | String.t()],
            abs_tol: number() | nil,
            rel_tol: number() | nil,
            max_nfev: pos_integer() | nil,
            min_ledger_samples: non_neg_integer() | nil,
            integrator: :dp54 | :rk4 | nil,
            integrator_options: IntegratorOptions.t() | keyword() | nil,
            gtol: number() | nil,
            ftol: number() | nil,
            xtol: number() | nil,
            geometry_thresholds:
              Thresholds.t() | %{cond_cutoff: number(), gdop_cutoff: number()} | {number(), number()} | nil,
            drag: Drag.Parameters.t() | nil,
            space_weather: SpaceWeather.t() | Drag.SpaceWeather.t() | nil,
            space_weather_policy: SpaceWeather.Policy.t() | keyword() | nil,
            propagation_context: PropagationContext.t() | nil,
            orientation_provider: Iers2010EarthOrientationProvider.t() | nil
          }

    @doc "Return default state-only orbit fit options (`estimator: :auto`)."
    @spec default() :: t()
    def default, do: %__MODULE__{}

    @doc """
    Build options selecting the damped finite-difference trust-region estimator
    with `linear_solve` (`:owned_gaussian_first_tie`, the default of `sidereon-core`, or
    `:nalgebra_lu`).
    """
    @spec trust_region(linear_solve() | nil) :: t()
    def trust_region(linear_solve \\ nil) do
      %__MODULE__{estimator: :trust_region, linear_solve: linear_solve}
    end
  end

  defmodule OrbitFitReport do
    @moduledoc "Batch orbit-fit report."

    @enforce_keys [:fits, :ledger]
    defstruct [:fits, :ledger]

    @type t :: %__MODULE__{fits: [OrbitFitSolution.t()], ledger: OrbitResidualLedger.t()}
  end

  @type satellite_id :: String.t() | {String.t(), pos_integer()} | {atom(), pos_integer()}
  @type validity :: :strict | :permissive
  @type departure :: :before_coverage | :after_coverage | nil
  @typedoc """
  Reason a fit gives no result. `{:invalid_input, reason}` is the core's refusal of
  a setting of the propagation, such as `rel_tol` with a method that does not read it.
  """
  @type error_reason ::
          :empty_selection
          | :invalid_option
          | :too_few_samples
          | :non_monotonic_epochs
          | :mixed_timescales
          | :invalid_epoch
          | :invalid_observation
          | :frame
          | :propagation
          | {:invalid_input, String.t()}
          | :least_squares
          | :singular_geometry
          | :did_not_converge
          | :rtn_frame
          | {:ut1_outside_coverage, :before_coverage | :after_coverage}
          | :ut1_validity_mismatch
          | term()

  @type fit_options :: keyword() | OrbitFitOptions.t()

  @doc """
  Evaluate an `EarthOrientationHandle` at `tdb_seconds` past J2000 using the
  built-in `TdbEarthOrientationProvider`.
  """
  @spec tdb_orientation_handle(number(), validity()) ::
          {:ok, EarthOrientationHandle.t()} | {:error, FrameTransformError.t()}
  def tdb_orientation_handle(tdb_seconds, mode \\ CoreDefaults.get(:time_tables, :validity))
      when is_number(tdb_seconds) and mode in [:strict, :permissive] do
    case NIF.orbit_fit_tdb_orientation_handle(tdb_seconds / 1.0, mode) do
      {:ok, handle} -> {:ok, %EarthOrientationHandle{handle: handle}}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc "Fit one satellite from a parsed SP3 product."
  @spec fit_sp3_precise_orbit(SP3.t(), satellite_id(), fit_options()) ::
          {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_sp3_precise_orbit(%SP3{} = sp3, satellite_id, opts \\ []) do
    unwrap_strict(fit_sp3_precise_orbit_with_validity(sp3, satellite_id, opts, :strict))
  end

  @doc "Fit one satellite from a parsed SP3 product under an explicit UT1 validity mode."
  @spec fit_sp3_precise_orbit_with_validity(SP3.t(), satellite_id(), fit_options(), validity()) ::
          {:ok, {OrbitFitReport.t(), departure()}} | {:error, error_reason()}
  def fit_sp3_precise_orbit_with_validity(%SP3{handle: handle}, satellite_id, opts, mode)
      when mode in [:strict, :permissive] do
    {letter, prn} = satellite(satellite_id)

    with {:ok, nif_opts, _provider} <- options(opts) do
      decode_validated(NIF.orbit_fit_sp3_precise_orbit_with_validity(handle, letter, prn, nif_opts, mode))
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :orbit_fit_sp3_precise_orbit_with_validity)
  end

  @doc "Fit one satellite from a parsed SP3 product with a caller-supplied arc-start initial state."
  @spec fit_sp3_precise_orbit_with_initial_state(SP3.t(), satellite_id(), Analytic.state(), fit_options()) ::
          {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_sp3_precise_orbit_with_initial_state(%SP3{} = sp3, satellite_id, initial_state, opts \\ []) do
    unwrap_strict(
      fit_sp3_precise_orbit_with_initial_state_with_validity(sp3, satellite_id, initial_state, opts, :strict)
    )
  end

  @doc "Fit one satellite from a parsed SP3 product with an initial state under an explicit UT1 validity mode."
  @spec fit_sp3_precise_orbit_with_initial_state_with_validity(
          SP3.t(),
          satellite_id(),
          Analytic.state(),
          fit_options(),
          validity()
        ) :: {:ok, {OrbitFitReport.t(), departure()}} | {:error, error_reason()}
  def fit_sp3_precise_orbit_with_initial_state_with_validity(
        %SP3{handle: handle},
        satellite_id,
        initial_state,
        opts,
        mode
      )
      when mode in [:strict, :permissive] do
    {letter, prn} = satellite(satellite_id)

    with {:ok, nif_opts, _provider} <- options(opts),
         {:ok, seed} <- encode_initial_state(initial_state) do
      decode_validated(
        NIF.orbit_fit_sp3_precise_orbit_with_initial_state_with_validity(
          handle,
          letter,
          prn,
          seed,
          nif_opts,
          mode
        )
      )
    end
  rescue
    e in ErlangError ->
      NifCall.error(e, __STACKTRACE__, :orbit_fit_sp3_precise_orbit_with_initial_state_with_validity)
  end

  @doc "Fit selected satellites from a parsed SP3 product."
  @spec fit_sp3_precise_orbits(SP3.t(), [satellite_id()], fit_options()) ::
          {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_sp3_precise_orbits(%SP3{} = sp3, satellite_ids, opts \\ []) when is_list(satellite_ids) do
    unwrap_strict(fit_sp3_precise_orbits_with_validity(sp3, satellite_ids, opts, :strict))
  end

  @doc "Fit selected satellites from a parsed SP3 product under an explicit UT1 validity mode."
  @spec fit_sp3_precise_orbits_with_validity(SP3.t(), [satellite_id()], fit_options(), validity()) ::
          {:ok, {OrbitFitReport.t(), departure()}} | {:error, error_reason()}
  def fit_sp3_precise_orbits_with_validity(%SP3{handle: handle}, satellite_ids, opts, mode)
      when is_list(satellite_ids) and mode in [:strict, :permissive] do
    with {:ok, nif_opts, _provider} <- options(opts) do
      decode_validated(
        NIF.orbit_fit_sp3_precise_orbits_with_validity(handle, Enum.map(satellite_ids, &satellite/1), nif_opts, mode)
      )
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :orbit_fit_sp3_precise_orbits_with_validity)
  end

  @doc "Fit every satellite declared in a parsed SP3 product."
  @spec fit_all_sp3_precise_orbits(SP3.t(), fit_options()) :: {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_all_sp3_precise_orbits(%SP3{} = sp3, opts \\ []) do
    unwrap_strict(fit_all_sp3_precise_orbits_with_validity(sp3, opts, :strict))
  end

  @doc "Fit every satellite declared in a parsed SP3 product under an explicit UT1 validity mode."
  @spec fit_all_sp3_precise_orbits_with_validity(SP3.t(), fit_options(), validity()) ::
          {:ok, {OrbitFitReport.t(), departure()}} | {:error, error_reason()}
  def fit_all_sp3_precise_orbits_with_validity(%SP3{handle: handle}, opts, mode) when mode in [:strict, :permissive] do
    with {:ok, nif_opts, _provider} <- options(opts) do
      decode_validated(NIF.orbit_fit_all_sp3_precise_orbits_with_validity(handle, nif_opts, mode))
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :orbit_fit_all_sp3_precise_orbits_with_validity)
  end

  @doc """
  Fit one satellite from a parsed ECEF SP3 product.

  Defaults to the built-in `TdbEarthOrientationProvider` unless
  `:orientation_provider` is passed in options.
  """
  @spec fit_sp3_ecef_precise_orbit(SP3.t(), satellite_id(), fit_options()) ::
          {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_sp3_ecef_precise_orbit(%SP3{} = sp3, satellite_id, opts \\ []) do
    unwrap_strict(fit_sp3_ecef_precise_orbit_with_validity(sp3, satellite_id, opts, :strict))
  end

  @doc "Fit one satellite from a parsed ECEF SP3 product under an explicit UT1 validity mode."
  @spec fit_sp3_ecef_precise_orbit_with_validity(SP3.t(), satellite_id(), fit_options(), validity()) ::
          {:ok, {OrbitFitReport.t(), departure()}} | {:error, error_reason()}
  def fit_sp3_ecef_precise_orbit_with_validity(%SP3{handle: handle}, satellite_id, opts, mode)
      when mode in [:strict, :permissive] do
    {letter, prn} = satellite(satellite_id)

    with {:ok, nif_opts, provider} <- options(opts) do
      decode_validated(
        NIF.orbit_fit_sp3_ecef_precise_orbit_with_validity(handle, letter, prn, nif_opts, mode, provider)
      )
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :orbit_fit_sp3_ecef_precise_orbit_with_validity)
  end

  @doc "Fit selected satellites from a parsed ECEF SP3 product."
  @spec fit_sp3_ecef_precise_orbits(SP3.t(), [satellite_id()], fit_options()) ::
          {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_sp3_ecef_precise_orbits(%SP3{} = sp3, satellite_ids, opts \\ []) when is_list(satellite_ids) do
    unwrap_strict(fit_sp3_ecef_precise_orbits_with_validity(sp3, satellite_ids, opts, :strict))
  end

  @doc "Fit selected satellites from a parsed ECEF SP3 product under an explicit UT1 validity mode."
  @spec fit_sp3_ecef_precise_orbits_with_validity(SP3.t(), [satellite_id()], fit_options(), validity()) ::
          {:ok, {OrbitFitReport.t(), departure()}} | {:error, error_reason()}
  def fit_sp3_ecef_precise_orbits_with_validity(%SP3{handle: handle}, satellite_ids, opts, mode)
      when is_list(satellite_ids) and mode in [:strict, :permissive] do
    with {:ok, nif_opts, provider} <- options(opts) do
      decode_validated(
        NIF.orbit_fit_sp3_ecef_precise_orbits_with_validity(
          handle,
          Enum.map(satellite_ids, &satellite/1),
          nif_opts,
          mode,
          provider
        )
      )
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :orbit_fit_sp3_ecef_precise_orbits_with_validity)
  end

  @doc "Fit every satellite declared in a parsed ECEF SP3 product."
  @spec fit_all_sp3_ecef_precise_orbits(SP3.t(), fit_options()) ::
          {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_all_sp3_ecef_precise_orbits(%SP3{} = sp3, opts \\ []) do
    unwrap_strict(fit_all_sp3_ecef_precise_orbits_with_validity(sp3, opts, :strict))
  end

  @doc "Fit every satellite declared in a parsed ECEF SP3 product under an explicit UT1 validity mode."
  @spec fit_all_sp3_ecef_precise_orbits_with_validity(SP3.t(), fit_options(), validity()) ::
          {:ok, {OrbitFitReport.t(), departure()}} | {:error, error_reason()}
  def fit_all_sp3_ecef_precise_orbits_with_validity(%SP3{handle: handle}, opts, mode)
      when mode in [:strict, :permissive] do
    with {:ok, nif_opts, provider} <- options(opts) do
      decode_validated(NIF.orbit_fit_all_sp3_ecef_precise_orbits_with_validity(handle, nif_opts, mode, provider))
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :orbit_fit_all_sp3_ecef_precise_orbits_with_validity)
  end

  @doc "Fit one satellite from a precise-ephemeris sample slice."
  @spec fit_precise_ephemeris_sample_orbit([PreciseEphemerisSample.t()], satellite_id(), fit_options()) ::
          {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_precise_ephemeris_sample_orbit(samples, satellite_id, opts \\ []) do
    unwrap_strict(fit_precise_ephemeris_sample_orbit_with_validity(samples, satellite_id, opts, :strict))
  end

  @doc "Fit one satellite from a precise-ephemeris sample slice under an explicit UT1 validity mode."
  @spec fit_precise_ephemeris_sample_orbit_with_validity(
          [PreciseEphemerisSample.t()],
          satellite_id(),
          fit_options(),
          validity()
        ) :: {:ok, {OrbitFitReport.t(), departure()}} | {:error, error_reason()}
  def fit_precise_ephemeris_sample_orbit_with_validity(samples, satellite_id, opts, mode)
      when mode in [:strict, :permissive] do
    {letter, prn} = satellite(satellite_id)

    with {:ok, nif_opts, _provider} <- options(opts),
         {:ok, sample_terms} <- sample_terms(samples) do
      decode_validated(
        NIF.orbit_fit_precise_ephemeris_sample_orbit_with_validity(sample_terms, letter, prn, nif_opts, mode)
      )
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :orbit_fit_precise_ephemeris_sample_orbit_with_validity)
  end

  @doc "Fit one satellite from precise ephemeris samples with a caller-supplied initial state."
  @spec fit_precise_ephemeris_sample_orbit_with_initial_state(
          [PreciseEphemerisSample.t()],
          satellite_id(),
          Analytic.state(),
          fit_options()
        ) :: {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_precise_ephemeris_sample_orbit_with_initial_state(samples, satellite_id, initial_state, opts \\ []) do
    unwrap_strict(
      fit_precise_ephemeris_sample_orbit_with_initial_state_with_validity(
        samples,
        satellite_id,
        initial_state,
        opts,
        :strict
      )
    )
  end

  @doc "Fit one satellite from precise ephemeris samples with an initial state under an explicit UT1 validity mode."
  @spec fit_precise_ephemeris_sample_orbit_with_initial_state_with_validity(
          [PreciseEphemerisSample.t()],
          satellite_id(),
          Analytic.state(),
          fit_options(),
          validity()
        ) :: {:ok, {OrbitFitReport.t(), departure()}} | {:error, error_reason()}
  def fit_precise_ephemeris_sample_orbit_with_initial_state_with_validity(
        samples,
        satellite_id,
        initial_state,
        opts,
        mode
      )
      when mode in [:strict, :permissive] do
    {letter, prn} = satellite(satellite_id)

    with {:ok, nif_opts, _provider} <- options(opts),
         {:ok, sample_terms} <- sample_terms(samples),
         {:ok, seed} <- encode_initial_state(initial_state) do
      decode_validated(
        NIF.orbit_fit_precise_ephemeris_sample_orbit_with_initial_state_with_validity(
          sample_terms,
          letter,
          prn,
          seed,
          nif_opts,
          mode
        )
      )
    end
  rescue
    e in ErlangError ->
      NifCall.error(
        e,
        __STACKTRACE__,
        :orbit_fit_precise_ephemeris_sample_orbit_with_initial_state_with_validity
      )
  end

  @doc "Fit selected satellites from precise ephemeris samples."
  @spec fit_precise_ephemeris_sample_orbits([PreciseEphemerisSample.t()], [satellite_id()], fit_options()) ::
          {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_precise_ephemeris_sample_orbits(samples, satellite_ids, opts \\ []) when is_list(satellite_ids) do
    unwrap_strict(fit_precise_ephemeris_sample_orbits_with_validity(samples, satellite_ids, opts, :strict))
  end

  @doc "Fit selected satellites from precise ephemeris samples under an explicit UT1 validity mode."
  @spec fit_precise_ephemeris_sample_orbits_with_validity(
          [PreciseEphemerisSample.t()],
          [satellite_id()],
          fit_options(),
          validity()
        ) :: {:ok, {OrbitFitReport.t(), departure()}} | {:error, error_reason()}
  def fit_precise_ephemeris_sample_orbits_with_validity(samples, satellite_ids, opts, mode)
      when is_list(satellite_ids) and mode in [:strict, :permissive] do
    with {:ok, nif_opts, _provider} <- options(opts),
         {:ok, sample_terms} <- sample_terms(samples) do
      decode_validated(
        NIF.orbit_fit_precise_ephemeris_sample_orbits_with_validity(
          sample_terms,
          Enum.map(satellite_ids, &satellite/1),
          nif_opts,
          mode
        )
      )
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :orbit_fit_precise_ephemeris_sample_orbits_with_validity)
  end

  @doc "Fit one satellite from ECEF state samples paired with evaluated Earth orientations."
  @spec fit_precise_ephemeris_state_sample_orbit(
          [OrientedPreciseEphemerisStateSample.t()],
          satellite_id(),
          fit_options()
        ) :: {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_precise_ephemeris_state_sample_orbit(samples, satellite_id, opts \\ []) do
    unwrap_strict(fit_precise_ephemeris_state_sample_orbit_with_validity(samples, satellite_id, opts, :strict))
  end

  @doc "Fit one satellite from oriented ECEF state samples under an explicit UT1 validity mode."
  @spec fit_precise_ephemeris_state_sample_orbit_with_validity(
          [OrientedPreciseEphemerisStateSample.t()],
          satellite_id(),
          fit_options(),
          validity()
        ) :: {:ok, {OrbitFitReport.t(), departure()}} | {:error, error_reason()}
  def fit_precise_ephemeris_state_sample_orbit_with_validity(samples, satellite_id, opts, mode)
      when mode in [:strict, :permissive] do
    {letter, prn} = satellite(satellite_id)

    with {:ok, nif_opts, _provider} <- options(opts),
         {:ok, sample_terms} <- oriented_sample_terms(samples) do
      decode_validated(
        NIF.orbit_fit_precise_ephemeris_state_sample_orbit_with_validity(sample_terms, letter, prn, nif_opts, mode)
      )
    end
  rescue
    e in ErlangError ->
      NifCall.error(e, __STACKTRACE__, :orbit_fit_precise_ephemeris_state_sample_orbit_with_validity)
  end

  @doc "Fit selected satellites from ECEF state samples paired with evaluated Earth orientations."
  @spec fit_precise_ephemeris_state_sample_orbits(
          [OrientedPreciseEphemerisStateSample.t()],
          [satellite_id()],
          fit_options()
        ) :: {:ok, OrbitFitReport.t()} | {:error, error_reason()}
  def fit_precise_ephemeris_state_sample_orbits(samples, satellite_ids, opts \\ []) when is_list(satellite_ids) do
    unwrap_strict(fit_precise_ephemeris_state_sample_orbits_with_validity(samples, satellite_ids, opts, :strict))
  end

  @doc "Fit selected satellites from oriented ECEF state samples under an explicit UT1 validity mode."
  @spec fit_precise_ephemeris_state_sample_orbits_with_validity(
          [OrientedPreciseEphemerisStateSample.t()],
          [satellite_id()],
          fit_options(),
          validity()
        ) :: {:ok, {OrbitFitReport.t(), departure()}} | {:error, error_reason()}
  def fit_precise_ephemeris_state_sample_orbits_with_validity(samples, satellite_ids, opts, mode)
      when is_list(satellite_ids) and mode in [:strict, :permissive] do
    with {:ok, nif_opts, _provider} <- options(opts),
         {:ok, sample_terms} <- oriented_sample_terms(samples) do
      decode_validated(
        NIF.orbit_fit_precise_ephemeris_state_sample_orbits_with_validity(
          sample_terms,
          Enum.map(satellite_ids, &satellite/1),
          nif_opts,
          mode
        )
      )
    end
  rescue
    e in ErlangError ->
      NifCall.error(e, __STACKTRACE__, :orbit_fit_precise_ephemeris_state_sample_orbits_with_validity)
  end

  defp unwrap_strict({:ok, {report, nil}}), do: {:ok, report}
  defp unwrap_strict({:error, _} = err), do: err

  defp decode_validated({:ok, {raw_report, departure}}), do: {:ok, {report(raw_report), departure}}
  defp decode_validated({:error, _} = err), do: err
  defp decode_validated(other), do: {:error, other}

  @fit_option_keys [
    :estimator,
    :linear_solve,
    :forces,
    :tolerance,
    :abs_tol,
    :rel_tol,
    :max_nfev,
    :min_ledger_samples,
    :integrator,
    :integrator_options,
    :gtol,
    :ftol,
    :xtol,
    :geometry_thresholds,
    :drag,
    :space_weather,
    :space_weather_policy,
    :propagation_context,
    :orientation_provider
  ]

  @space_weather_policy_keys [
    :allow_interpolated,
    :allow_not_observed,
    :allow_daily_predicted,
    :allow_monthly_predicted,
    :require_geomagnetic
  ]

  @integration_methods [
    :automatic,
    :runge_kutta_4,
    :dormand_prince_54,
    :dormand_prince_853
  ]

  @doc false
  def encode_fit_options(opts) do
    with {:ok, nif_opts, _provider} <- options(opts) do
      {:ok, nif_opts}
    end
  end

  @doc false
  def encode_fit_options_detailed(opts) do
    case options_detailed(opts) do
      {:ok, _nif_opts, provider} when not is_nil(provider) ->
        {:error, {"gap_fit.fit.orientation_provider", "not supported for gap_fit"}}

      {:ok, nif_opts, nil} ->
        {:ok, nif_opts}

      {:error, {field, reason}} ->
        {:error, {"gap_fit.fit." <> field, reason}}
    end
  end

  defp options(opts) do
    case options_detailed(opts) do
      {:ok, nif_opts, provider} -> {:ok, nif_opts, provider}
      {:error, _detail} -> {:error, :invalid_option}
    end
  end

  defp options_detailed(%OrbitFitOptions{} = opts) do
    opts = CoreDefaults.fill(opts, :orbit_fit)

    with {:ok, forces} <- encode_forces(opts.forces),
         {:ok, abs_tol} <- encode_opt_float(opts.abs_tol, "abs_tol"),
         {:ok, rel_tol} <- encode_opt_float(opts.rel_tol, "rel_tol"),
         {:ok, max_nfev} <- encode_usize(opts.max_nfev, "max_nfev"),
         {:ok, min_ledger_samples} <- encode_usize(opts.min_ledger_samples, "min_ledger_samples"),
         {:ok, estimator} <- encode_estimator(opts.estimator),
         {:ok, linear_solve} <- encode_linear_solve(opts.linear_solve),
         {:ok, gtol} <- encode_opt_float(opts.gtol, "gtol"),
         {:ok, ftol} <- encode_opt_float(opts.ftol, "ftol"),
         {:ok, xtol} <- encode_opt_float(opts.xtol, "xtol"),
         {:ok, geometry_thresholds} <- encode_geometry_thresholds(opts.geometry_thresholds),
         {:ok, drag} <- encode_drag(opts.drag),
         {:ok, weather, weather_fixed, policy} <-
           encode_space_weather(opts.space_weather, opts.space_weather_policy),
         {:ok, context} <- encode_handle(opts.propagation_context, PropagationContext, "propagation_context"),
         {:ok, provider} <-
           encode_handle(opts.orientation_provider, Iers2010EarthOrientationProvider, "orientation_provider"),
         {:ok, integrator} <- encode_integrator(opts.integrator),
         {:ok, integrator_options} <- encode_integrator_options(opts.integrator_options, integrator, abs_tol, rel_tol) do
      {:ok,
       %{
         forces: forces,
         max_nfev: max_nfev,
         min_ledger_samples: min_ledger_samples,
         estimator: estimator,
         linear_solve: linear_solve,
         integrator: integrator,
         integrator_options: integrator_options,
         gtol: gtol,
         ftol: ftol,
         xtol: xtol,
         geometry_thresholds: geometry_thresholds,
         drag: drag,
         space_weather: weather,
         space_weather_fixed: weather_fixed,
         space_weather_policy: policy,
         propagation_context: context
       }, provider}
    end
  end

  defp options_detailed(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case OptionKeys.only(opts, @fit_option_keys) do
        {:unknown, unknown} ->
          {:error, {Atom.to_string(unknown), "unknown orbit fit option"}}

        {:ok, opts} ->
          tolerance = Keyword.get(opts, :tolerance)

          options_detailed(%OrbitFitOptions{
            estimator: Keyword.get(opts, :estimator, :auto),
            linear_solve: Keyword.get(opts, :linear_solve),
            forces: Keyword.get(opts, :forces, [:earth_phase_a]),
            abs_tol: Keyword.get(opts, :abs_tol, tolerance),
            rel_tol: Keyword.get(opts, :rel_tol, if(dormand_prince_54?(opts), do: tolerance)),
            max_nfev: Keyword.get(opts, :max_nfev),
            min_ledger_samples: Keyword.get(opts, :min_ledger_samples),
            integrator: Keyword.get(opts, :integrator),
            integrator_options: Keyword.get(opts, :integrator_options),
            gtol: Keyword.get(opts, :gtol),
            ftol: Keyword.get(opts, :ftol),
            xtol: Keyword.get(opts, :xtol),
            geometry_thresholds: Keyword.get(opts, :geometry_thresholds),
            drag: Keyword.get(opts, :drag),
            space_weather: Keyword.get(opts, :space_weather),
            space_weather_policy: Keyword.get(opts, :space_weather_policy),
            propagation_context: Keyword.get(opts, :propagation_context),
            orientation_provider: Keyword.get(opts, :orientation_provider)
          })
      end
    else
      {:error, {"options", "must be an OrbitFitOptions struct or keyword list"}}
    end
  end

  defp options_detailed(_opts), do: {:error, {"options", "must be an OrbitFitOptions struct or keyword list"}}

  # Only DP54 has a relative tolerance of its own.
  defp dormand_prince_54?(opts) do
    method =
      case Keyword.get(opts, :integrator_options) do
        %IntegratorOptions{method: method} -> method
        settings when is_list(settings) -> if Keyword.keyword?(settings), do: settings[:method]
        _none -> nil
      end

    method == :dormand_prince_54 or (method in [nil, :automatic] and opts[:integrator] == :dp54)
  end

  defp encode_forces(forces) when is_list(forces) do
    tokens = Enum.map(forces, &Propagator.force_token/1)

    if Enum.all?(tokens, &(is_binary(&1) and String.valid?(&1))) do
      {:ok, tokens}
    else
      {:error, {"forces", "invalid force model specification"}}
    end
  rescue
    _ -> {:error, {"forces", "invalid force model specification"}}
  end

  defp encode_forces(_), do: {:error, {"forces", "must be a list"}}

  defp encode_finite_float(value, field) do
    Numbers.finite_float(value, on_error: fn _ -> {field, "must be a finite number"} end)
  end

  defp encode_opt_float(nil, _field), do: {:ok, nil}
  defp encode_opt_float(value, field), do: encode_finite_float(value, field)

  defp encode_usize(value, field) do
    Numbers.integer(value, :usize, on_error: fn _ -> {field, "must be a non-negative integer"} end)
  end

  defp encode_estimator(:auto), do: {:ok, "auto"}
  defp encode_estimator(:normalized_qr), do: {:ok, "normalized_qr"}
  defp encode_estimator(:trust_region), do: {:ok, "trust_region"}
  defp encode_estimator(_), do: {:error, {"estimator", "must be :auto, :normalized_qr, or :trust_region"}}

  defp encode_linear_solve(nil), do: {:ok, nil}
  defp encode_linear_solve(:nalgebra_lu), do: {:ok, "nalgebra_lu"}
  defp encode_linear_solve(:owned_gaussian_first_tie), do: {:ok, "owned_gaussian_first_tie"}

  defp encode_linear_solve(_), do: {:error, {"linear_solve", "must be :owned_gaussian_first_tie or :nalgebra_lu"}}

  defp encode_integrator(nil), do: {:ok, nil}
  defp encode_integrator(:dp54), do: {:ok, :dp54}
  defp encode_integrator(:rk4), do: {:ok, :rk4}
  defp encode_integrator(_), do: {:error, {"integrator", "must be :dp54 or :rk4"}}

  defp encode_integrator_options(options, integrator, abs_tol, rel_tol) do
    with {:ok, opts} <- IntegratorOptions.for_fit(options, NIF.orbit_fit_integration_defaults()),
         {:ok, encoded} <- encode_integrator_options(IntegratorOptions.with_integrator(opts, integrator)) do
      stated = Map.reject(%{abs_tol: abs_tol, rel_tol: rel_tol}, fn {_key, value} -> is_nil(value) end)
      {:ok, Map.merge(encoded, stated)}
    else
      :error ->
        {:error, {"integrator_options", "must be an IntegratorOptions struct or a keyword list of its fields"}}

      {:error, _detail} = error ->
        error
    end
  end

  defp encode_integrator_options(%IntegratorOptions{} = opts) do
    with {:ok, abs_tol} <- encode_finite_float(opts.abs_tol, "integrator_options.abs_tol"),
         {:ok, rel_tol} <- encode_finite_float(opts.rel_tol, "integrator_options.rel_tol"),
         {:ok, min_step} <- encode_finite_float(opts.min_step, "integrator_options.min_step"),
         {:ok, max_step} <- encode_finite_float(opts.max_step, "integrator_options.max_step"),
         {:ok, initial_step} <- encode_finite_float(opts.initial_step, "integrator_options.initial_step"),
         {:ok, max_steps} <- encode_u32(opts.max_steps, "integrator_options.max_steps"),
         :ok <- encode_boolean(opts.dense_output, "integrator_options.dense_output"),
         {:ok, method} <- encode_integration_method(opts.method) do
      {:ok,
       %{
         abs_tol: abs_tol,
         rel_tol: rel_tol,
         min_step: min_step,
         max_step: max_step,
         initial_step: initial_step,
         max_steps: max_steps,
         dense_output: opts.dense_output,
         method: method
       }}
    end
  end

  defp encode_integration_method(nil), do: {:ok, nil}
  defp encode_integration_method(method) when method in @integration_methods, do: {:ok, method}

  defp encode_integration_method(_) do
    {:error,
     {"integrator_options.method",
      "must be :automatic, :runge_kutta_4, :dormand_prince_54, :dormand_prince_853, or nil"}}
  end

  defp encode_geometry_thresholds(nil), do: {:ok, nil}

  defp encode_geometry_thresholds(%Thresholds{cond_cutoff: c, gdop_cutoff: g}), do: encode_positive_thresholds(c, g)

  defp encode_geometry_thresholds(%{cond_cutoff: c, gdop_cutoff: g} = map) when map_size(map) == 2,
    do: encode_positive_thresholds(c, g)

  defp encode_geometry_thresholds({c, g}), do: encode_positive_thresholds(c, g)

  defp encode_geometry_thresholds(_),
    do: {:error, {"geometry_thresholds", "must be positive finite {cond_cutoff, gdop_cutoff}"}}

  defp encode_positive_thresholds(c, g) do
    with {:ok, cf} <-
           Numbers.finite_float(c,
             on_error: fn _ -> {"geometry_thresholds.cond_cutoff", "not a positive finite number"} end
           ),
         {:ok, gf} <-
           Numbers.finite_float(g,
             on_error: fn _ -> {"geometry_thresholds.gdop_cutoff", "not a positive finite number"} end
           ) do
      cond do
        cf <= 0.0 ->
          {:error, {"geometry_thresholds.cond_cutoff", "not a positive finite number"}}

        gf <= 0.0 ->
          {:error, {"geometry_thresholds.gdop_cutoff", "not a positive finite number"}}

        true ->
          {:ok, {cf, gf}}
      end
    end
  end

  defp encode_drag(nil), do: {:ok, nil}

  defp encode_drag(%Drag.Parameters{space_weather: %Drag.SpaceWeather{} = sw} = drag) do
    with {:ok, bc} <- encode_finite_float(drag.bc_factor_m2_kg, "drag.bc_factor_m2_kg"),
         {:ok, f107} <- encode_finite_float(sw.f107, "drag.space_weather.f107"),
         {:ok, f107a} <- encode_finite_float(sw.f107a, "drag.space_weather.f107a"),
         {:ok, ap} <- encode_finite_float(sw.ap, "drag.space_weather.ap"),
         {:ok, cutoff} <- encode_finite_float(drag.cutoff_altitude_km, "drag.cutoff_altitude_km") do
      {:ok,
       %{
         bc_factor_m2_kg: bc,
         f107: f107,
         f107a: f107a,
         ap: ap,
         cutoff_altitude_km: cutoff
       }}
    end
  end

  defp encode_drag(_), do: {:error, {"drag", "must be a Drag.Parameters struct"}}

  defp encode_space_weather(nil, nil), do: {:ok, nil, nil, nil}

  defp encode_space_weather(nil, _policy), do: {:error, {"space_weather_policy", "requires a SpaceWeather table"}}

  defp encode_space_weather(%SpaceWeather{handle: handle}, policy) when is_reference(handle) do
    with {:ok, encoded_policy} <- encode_policy(policy) do
      {:ok, handle, nil, encoded_policy}
    end
  end

  defp encode_space_weather(%Drag.SpaceWeather{} = sw, nil) do
    with {:ok, f107} <- encode_finite_float(sw.f107, "space_weather.f107"),
         {:ok, f107a} <- encode_finite_float(sw.f107a, "space_weather.f107a"),
         {:ok, ap} <- encode_finite_float(sw.ap, "space_weather.ap") do
      {:ok, nil, %{f107: f107, f107a: f107a, ap: ap}, nil}
    end
  end

  defp encode_space_weather(%Drag.SpaceWeather{}, _policy),
    do: {:error, {"space_weather_policy", "not supported for fixed SpaceWeather"}}

  defp encode_space_weather(_, _policy),
    do: {:error, {"space_weather", "must be a SpaceWeather table or Drag.SpaceWeather struct"}}

  defp encode_u32(value, field) do
    Numbers.integer(value, :u32, on_error: fn _ -> {field, "must be a 32-bit non-negative integer"} end)
  end

  defp encode_boolean(value, _field) when is_boolean(value), do: :ok
  defp encode_boolean(_value, field), do: {:error, {field, "must be a boolean"}}

  defp encode_handle(nil, _module, _field), do: {:ok, nil}

  defp encode_handle(%module{handle: handle}, module, _field) when is_reference(handle), do: {:ok, handle}

  defp encode_handle(_, _module, field), do: {:error, {field, "invalid handle"}}

  defp encode_policy(nil), do: {:ok, nil}

  defp encode_policy(%SpaceWeather.Policy{} = policy) do
    map = Map.from_struct(policy)

    case Enum.find(@space_weather_policy_keys, fn key -> not is_boolean(Map.get(map, key)) end) do
      nil ->
        {:ok, SpaceWeather.policy_to_native(policy)}

      bad_key ->
        {:error, {"space_weather_policy.#{bad_key}", "must be a boolean"}}
    end
  end

  defp encode_policy(policy) when is_list(policy) do
    if Keyword.keyword?(policy) do
      case OptionKeys.only(policy, @space_weather_policy_keys) do
        {:unknown, unknown} ->
          {:error, {"space_weather_policy.#{unknown}", "unknown space weather policy option"}}

        {:ok, policy} ->
          case Enum.find(policy, fn {_key, val} -> not is_boolean(val) end) do
            {bad_key, _val} ->
              {:error, {"space_weather_policy.#{bad_key}", "must be a boolean"}}

            nil ->
              {:ok, SpaceWeather.policy_to_native(policy)}
          end
      end
    else
      {:error, {"space_weather_policy", "must be a SpaceWeather.Policy struct or keyword list"}}
    end
  end

  defp encode_policy(_), do: {:error, {"space_weather_policy", "must be a SpaceWeather.Policy struct or keyword list"}}

  defp encode_initial_state({epoch, {rx, ry, rz}, {vx, vy, vz}})
       when is_number(epoch) and is_number(rx) and is_number(ry) and is_number(rz) and is_number(vx) and is_number(vy) and
              is_number(vz) do
    {:ok, Analytic.native_state({epoch, {rx, ry, rz}, {vx, vy, vz}})}
  end

  defp encode_initial_state(%{epoch_tdb_seconds: epoch, position_km: pos, velocity_km_s: vel}) do
    encode_initial_state({epoch, pos, vel})
  end

  defp encode_initial_state(_), do: {:error, :invalid_option}

  defp sample_terms(samples) do
    samples
    |> Enum.reduce_while({:ok, []}, fn sample, {:ok, acc} ->
      case PreciseEphemerisSample.to_nif_tuple(sample) do
        {:ok, tuple} -> {:cont, {:ok, [tuple | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      {:error, _} = err -> err
    end
  end

  defp oriented_sample_terms(samples) do
    samples
    |> Enum.reduce_while({:ok, []}, fn
      %OrientedPreciseEphemerisStateSample{
        sample: %PreciseEphemerisStateSample{} = sample,
        orientation: %EarthOrientationHandle{handle: orientation}
      },
      {:ok, acc} ->
        case PreciseEphemerisStateSample.to_nif_tuple(sample) do
          {:ok, tuple} -> {:cont, {:ok, [{tuple, orientation} | acc]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end

      _, _acc ->
        {:halt, {:error, :invalid_observation}}
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      {:error, _} = err -> err
    end
  end

  defp report(value) do
    %OrbitFitReport{
      fits: Enum.map(value.fits, &solution/1),
      ledger: ledger(value.ledger)
    }
  end

  defp solution(value) do
    %OrbitFitSolution{
      satellite: value.satellite,
      initial_state: value.initial_state,
      covariance: covariance(value.covariance),
      geometry_quality: value.geometry_quality,
      seed_rms_3d_m: value.seed_rms_3d_m,
      fit_rms_3d_m: value.fit_rms_3d_m,
      iterations: value.iterations
    }
  end

  defp covariance(value) do
    %OrbitFitCovariance{kind: String.to_atom(value.kind), matrix: value.matrix}
  end

  defp ledger(value) do
    %OrbitResidualLedger{
      per_sat: Map.new(value.per_sat, fn {sat, stats} -> {sat, stats(stats)} end),
      per_constellation: Map.new(value.per_constellation, fn {system, stats} -> {system, stats(stats)} end),
      arc_span: value.arc_span
    }
  end

  defp stats(value) do
    %OrbitResidualStats{
      radial_rms_m: value.radial_rms_m,
      along_rms_m: value.along_rms_m,
      cross_rms_m: value.cross_rms_m,
      rms_3d_m: value.rms_3d_m,
      n: value.n,
      low_sample_count: value.low_sample_count
    }
  end

  defp satellite(<<letter::binary-size(1), prn_text::binary>>) do
    {letter, String.to_integer(prn_text)}
  end

  defp satellite({system, prn}) when is_integer(prn), do: {system_letter(system), prn}

  defp system_letter(:bds), do: system_letter(:beidou)

  defp system_letter(system) when is_atom(system) do
    case Sidereon.GNSS.System.letter(system) do
      {:ok, letter} -> letter
      _ -> Atom.to_string(system)
    end
  end

  defp system_letter(<<letter::binary-size(1)>>), do: letter
  defp system_letter(system) when is_binary(system), do: system
end

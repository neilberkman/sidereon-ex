defmodule Sidereon.OrbitDetermination.Parameters do
  @moduledoc """
  Fit an inertial initial state and selected force parameters to an arc of
  positions in GCRF or to Earth-fixed SP3 observations.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.Drag
  alias Sidereon.Forces
  alias Sidereon.GNSS.PreciseEphemerisSample
  alias Sidereon.GNSS.SP3
  alias Sidereon.Iers2010EarthOrientationProvider
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.OrbitDetermination.OrbitResidualStats
  alias Sidereon.OrbitScoring
  alias Sidereon.Propagator
  alias Sidereon.Propagator.Analytic
  alias Sidereon.Propagator.IntegratorOptions
  alias Sidereon.Propagator.PropagationContext
  alias Sidereon.Propagator.VariationalEpoch
  alias Sidereon.SpaceWeather

  defmodule InertialPositionSample do
    @moduledoc "A GCRF observation in metres with a time-scale-tagged epoch. This struct compares by value."
    @enforce_keys [:epoch, :position_gcrf_m]
    defstruct @enforce_keys
    @type t :: %__MODULE__{epoch: PreciseEphemerisSample.epoch(), position_gcrf_m: Analytic.vector()}
  end

  defmodule EstimatedForceParameter do
    @moduledoc "An initial and estimated force parameter in its model's units. This struct compares by value."
    @enforce_keys [:name, :initial_value, :value]
    defstruct @enforce_keys
    @type t :: %__MODULE__{name: String.t(), initial_value: float(), value: float()}
  end

  defmodule OrbitParameterCovariance do
    @moduledoc """
    Row-major parameter covariance and correlation matrices in fit parameter order.
    Without residual degrees of freedom, the covariance is unbounded.
    This struct compares by value.
    """
    @enforce_keys [:kind]
    defstruct [:kind, :matrix, :correlation, :variance_factor, :degrees_of_freedom]

    @type t :: %__MODULE__{
            kind: :estimated | :unbounded,
            matrix: [[float()]] | nil,
            correlation: [[float()]] | nil,
            variance_factor: float() | nil,
            degrees_of_freedom: non_neg_integer() | nil
          }
  end

  defmodule OrbitParameterFitError do
    @moduledoc "An orbit parameter fit refusal with its details."
    defstruct [:kind, :detail, :message]
    @type t :: %__MODULE__{kind: atom(), detail: map(), message: String.t()}

    defimpl String.Chars do
      def to_string(error), do: error.message
    end
  end

  defmodule OrbitRtnResidual do
    @moduledoc "Observed minus computed position in the radial, along-track and cross-track frame in metres. This struct compares by value."
    @enforce_keys [:epoch_tdb_j2000_s, :elapsed_tt_s, :radial_m, :along_m, :cross_m]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            epoch_tdb_j2000_s: float(),
            elapsed_tt_s: float(),
            radial_m: float(),
            along_m: float(),
            cross_m: float()
          }

    @doc "Return the observation epoch for variational propagation from the fitted initial state."
    @spec variational_epoch(t()) :: VariationalEpoch.t()
    def variational_epoch(%__MODULE__{} = residual) do
      %VariationalEpoch{tdb_j2000_s: residual.epoch_tdb_j2000_s, elapsed_tt_s: residual.elapsed_tt_s}
    end
  end

  defmodule OrbitParameterFit do
    @moduledoc """
    Initial state, estimated force parameters, covariance and post-fit residuals.
    Matrices take their row and column order from parameter_names.
    `iterations` counts Gauss–Newton steps.
    This struct compares by value.
    """

    @enforce_keys [
      :satellite,
      :initial_state,
      :force_parameters,
      :parameter_names,
      :covariance,
      :residuals,
      :residual_stats,
      :seed_rms_3d_m,
      :iterations,
      :condition_number,
      :sigmas,
      :named_correlations,
      :named_force_parameters
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            satellite: String.t(),
            initial_state: Analytic.state(),
            force_parameters: [EstimatedForceParameter.t()],
            parameter_names: [String.t()],
            covariance: OrbitParameterCovariance.t(),
            residuals: [OrbitRtnResidual.t()],
            residual_stats: OrbitResidualStats.t(),
            seed_rms_3d_m: float(),
            iterations: non_neg_integer(),
            condition_number: float(),
            sigmas: [float() | nil],
            named_correlations: %{optional(String.t()) => %{optional(String.t()) => float() | nil}},
            named_force_parameters: %{optional(String.t()) => EstimatedForceParameter.t()}
          }

    @doc "Return the standard deviation for a named parameter, if available."
    @spec sigma(t(), String.t()) :: float() | nil
    def sigma(%__MODULE__{} = fit, name) do
      with index when is_integer(index) <- Enum.find_index(fit.parameter_names, &(&1 == name)) do
        Enum.at(fit.sigmas, index)
      end
    end

    @doc "Return the correlation between two named parameters, if available."
    @spec correlation(t(), String.t(), String.t()) :: float() | nil
    def correlation(%__MODULE__{} = fit, first, second) do
      fit.named_correlations |> Map.get(first, %{}) |> Map.get(second)
    end

    @doc "Return the initial and estimated value of a named force parameter, if available."
    @spec force_parameter(t(), String.t()) :: EstimatedForceParameter.t() | nil
    def force_parameter(%__MODULE__{} = fit, name), do: Map.get(fit.named_force_parameters, name)
  end

  defmodule NormalizedQrOptions do
    @moduledoc """
    Scaling, tolerance, and evaluation controls for normalized-driver
    Gauss–Newton orbit parameter estimation with QR. This struct compares by value.
    """
    alias Sidereon.NIF

    @enforce_keys [
      :position_scale_m,
      :position_tolerance_m,
      :force_parameter_scales,
      :qr_threshold,
      :covariance_threshold,
      :max_evaluations
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            position_scale_m: float(),
            position_tolerance_m: float() | nil,
            force_parameter_scales: %{optional(String.t()) => float()},
            qr_threshold: float(),
            covariance_threshold: float(),
            max_evaluations: non_neg_integer()
          }

    @doc "Return the default normalized QR estimator options."
    @spec default() :: t()
    def default do
      from_nif(NIF.orbit_fit_normalized_qr_defaults())
    end

    @doc false
    @spec from_nif(map()) :: t()
    def from_nif(map) do
      struct!(__MODULE__, %{map | force_parameter_scales: Map.new(map.force_parameter_scales)})
    end
  end

  defmodule OrbitParameterEstimator do
    @moduledoc """
    Nonlinear least-squares estimator selection for orbit parameter fitting.

    Use `:column_scaled` for column-scaled normal equations or
    `{:normalized_qr, %NormalizedQrOptions{}}` for normalized-driver
    Gauss–Newton estimation with QR (the default).
    """
    alias Sidereon.NIF
    alias Sidereon.OrbitDetermination.Parameters.NormalizedQrOptions

    @type t :: :column_scaled | {:normalized_qr, NormalizedQrOptions.t()}

    @doc "Return the default orbit parameter estimator."
    @spec default() :: t()
    def default do
      case NIF.orbit_fit_estimator_default() do
        :column_scaled -> :column_scaled
        {:normalized_qr, options} -> {:normalized_qr, NormalizedQrOptions.from_nif(options)}
      end
    end

    @doc "Return the column-scaled normal-equation estimator."
    @spec column_scaled() :: :column_scaled
    def column_scaled, do: :column_scaled

    @doc "Return the normalized QR estimator with default or supplied options."
    @spec normalized_qr(NormalizedQrOptions.t()) :: {:normalized_qr, NormalizedQrOptions.t()}
    def normalized_qr(%NormalizedQrOptions{} = options \\ NormalizedQrOptions.default()), do: {:normalized_qr, options}
  end

  defmodule FormalOrbitParameterCovariance do
    @moduledoc """
    Unscaled formal parameter covariance and correlation matrices in fit
    parameter order. This struct compares by value.
    """
    @enforce_keys [:matrix, :correlation, :variance_factor, :degrees_of_freedom]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            matrix: [[float()]],
            correlation: [[float()]],
            variance_factor: float() | nil,
            degrees_of_freedom: non_neg_integer()
          }
  end

  defmodule FormalOrbitParameterFit do
    @moduledoc """
    Orbit parameter fit paired with its unscaled formal covariance when
    available. This struct compares by value.

    `evaluations` is Orekit's count for normalized QR and includes the seed
    evaluation. It is `nil` for column-scaled fits.
    """
    alias Sidereon.OrbitDetermination.Parameters.FormalOrbitParameterCovariance
    alias Sidereon.OrbitDetermination.Parameters.OrbitParameterFit

    @enforce_keys [:fit, :formal_covariance, :formal_sigmas, :formal_named_correlations]
    defstruct @enforce_keys ++ [evaluations: nil]

    @type t :: %__MODULE__{
            fit: OrbitParameterFit.t(),
            evaluations: non_neg_integer() | nil,
            formal_covariance: FormalOrbitParameterCovariance.t() | nil,
            formal_sigmas: [float() | nil],
            formal_named_correlations: %{optional(String.t()) => %{optional(String.t()) => float() | nil}}
          }

    @doc "Return the formal standard deviation for a named parameter, if available."
    @spec sigma(t(), String.t()) :: float() | nil
    def sigma(%__MODULE__{fit: fit, formal_sigmas: sigmas}, name) do
      with index when is_integer(index) <- Enum.find_index(fit.parameter_names, &(&1 == name)) do
        Enum.at(sigmas, index)
      end
    end

    @doc "Return the formal correlation between two named parameters, if available."
    @spec correlation(t(), String.t(), String.t()) :: float() | nil
    def correlation(%__MODULE__{formal_named_correlations: correlations}, first, second) do
      correlations |> Map.get(first, %{}) |> Map.get(second)
    end
  end

  defmodule OrbitParameterFitOptions do
    @moduledoc """
    Built-in force configuration, optional drag and additional models, and
    parameters to estimate. Observation noise is a per-component standard
    deviation in metres. The convergence threshold is a maximum component
    change in normalized driver coordinates for normalized QR and a full-step
    length in formal standard deviations for column-scaled estimation.

    A nil field uses its default. Normalized-driver Gauss–Newton with QR and
    Dormand–Prince 8(5,3) (DP853) reproduces Orekit 13.1.10's orbit-parameter
    estimator with equivalent input data and force models. The default
    `max_iterations` is 40. `OrbitParameterFit.iterations` counts Gauss–Newton
    steps. `FormalOrbitParameterFit.evaluations` includes the seed evaluation
    for normalized QR.

    For either estimator, an explicit integration method takes precedence.
    With `:automatic` or `nil`, `integrator: :rk4` selects RK4 and
    `integrator: :dp54` Dormand–Prince 5(4) (DP54).
    Otherwise the estimator selects its own default, DP853 for normalized
    QR and DP54 for column-scaled. Both estimators
    accept all three integrators.

    `integrator_options` takes a keyword list with the settings to change, such
    as `[abs_tol: 1.0e-10]`; the others keep the fit's own defaults. An
    `IntegratorOptions` struct states every setting. A setting that the method which
    runs does not read is refused where it differs from the default: `rel_tol` and
    `initial_step` with DP853; `abs_tol`, `rel_tol`, `min_step` and `max_step` with
    RK4. With DP853 a stated `abs_tol` is also refused beside the
    `position_tolerance_m` of `NormalizedQrOptions`, which replaces it.

    To select the 4.2.0 algorithm, set `estimator: :column_scaled`,
    `integrator: :dp54`, `integrator_options: IntegratorOptions.default()`, and
    `max_iterations: 25`.
    With column-scaled estimation, set `max_condition_number: :infinity`
    to accept every numerically regular normal system.
    """
    alias Sidereon.OrbitDetermination.Parameters.OrbitParameterEstimator

    defstruct forces: nil,
              drag: nil,
              space_weather: nil,
              space_weather_policy: nil,
              additional_forces: [],
              estimated_parameters: [],
              integrator: nil,
              integrator_options: nil,
              propagation_context: nil,
              observation_sigma_m: nil,
              max_iterations: nil,
              convergence_threshold: nil,
              max_condition_number: nil,
              min_ledger_samples: nil,
              estimator: nil

    @type t :: %__MODULE__{
            forces: list() | nil,
            drag: Drag.Parameters.t() | nil,
            space_weather: SpaceWeather.t() | nil,
            space_weather_policy: SpaceWeather.Policy.t() | keyword() | nil,
            additional_forces: [Forces.model()],
            estimated_parameters: [String.t()],
            integrator: :dp54 | :rk4 | nil,
            integrator_options: IntegratorOptions.t() | keyword() | nil,
            propagation_context: PropagationContext.t() | nil,
            observation_sigma_m: float() | nil,
            max_iterations: non_neg_integer() | nil,
            convergence_threshold: float() | nil,
            max_condition_number: float() | :infinity | nil,
            min_ledger_samples: non_neg_integer() | nil,
            estimator: OrbitParameterEstimator.t() | nil
          }
  end

  @typedoc "Policy for UT1 outside the orientation provider's coverage."
  @type validity :: :strict | :permissive
  @typedoc "The first UT1 table departure in a permissive fit."
  @type departure :: :before_coverage | :after_coverage | nil

  @doc "Return the six fitted initial-state parameter names in covariance order."
  @spec state_parameter_names() :: [String.t()]
  def state_parameter_names, do: NIF.orbit_fit_state_parameter_names()

  @doc "Fit a satellite's initial state and selected force parameters to GCRF position observations."
  @spec fit_inertial_orbit_parameters([InertialPositionSample.t()], OrbitScoring.satellite_id(), keyword()) ::
          {:ok, OrbitParameterFit.t()} | {:error, OrbitParameterFitError.t()}
  def fit_inertial_orbit_parameters(samples, satellite, opts \\ []) do
    with {:ok, {fit, nil}} <- fit_inertial_orbit_parameters_with_validity(samples, satellite, :strict, opts),
         do: {:ok, fit}
  end

  @doc "Fit GCRF position observations under an explicit UT1 policy and return any departure."
  @spec fit_inertial_orbit_parameters_with_validity(
          [InertialPositionSample.t()],
          OrbitScoring.satellite_id(),
          validity(),
          keyword()
        ) ::
          {:ok, {OrbitParameterFit.t(), departure()}} | {:error, OrbitParameterFitError.t()}
  @option_keys {[:initial_state, :options], error: :option_error}
  def fit_inertial_orbit_parameters_with_validity(samples, satellite, mode, opts \\ []) do
    with {:ok, sat} <- OrbitScoring.native_satellite(satellite),
         {:ok, samples} <- OrbitScoring.convert_all(samples, &native_sample/1),
         {:ok, options} <- native_options(Keyword.get(opts, :options, %OrbitParameterFitOptions{})) do
      decode(NIF.fit_inertial_orbit_parameters(samples, sat, initial_state(opts), options, mode))
    else
      {:error, _} = error -> decode(error)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :fit_inertial_orbit_parameters) |> decode()
  end

  @doc "Fit a satellite's initial state and selected force parameters to Earth-fixed SP3 positions."
  @spec fit_sp3_ecef_orbit_parameters(SP3.t(), OrbitScoring.satellite_id(), keyword()) ::
          {:ok, OrbitParameterFit.t()} | {:error, OrbitParameterFitError.t()}
  def fit_sp3_ecef_orbit_parameters(product, satellite, opts \\ []) do
    with {:ok, {fit, nil}} <- fit_sp3_ecef_orbit_parameters_with_validity(product, satellite, :strict, opts),
         do: {:ok, fit}
  end

  @doc "Fit Earth-fixed SP3 positions under an explicit UT1 policy and return any departure."
  @spec fit_sp3_ecef_orbit_parameters_with_validity(SP3.t(), OrbitScoring.satellite_id(), validity(), keyword()) ::
          {:ok, {OrbitParameterFit.t(), departure()}} | {:error, OrbitParameterFitError.t()}
  @option_keys {[:initial_state, :options, :orientation_provider], error: :option_error}
  def fit_sp3_ecef_orbit_parameters_with_validity(%SP3{handle: product}, satellite, mode, opts \\ []) do
    with {:ok, sat} <- OrbitScoring.native_satellite(satellite),
         {:ok, options} <- native_options(Keyword.get(opts, :options, %OrbitParameterFitOptions{})),
         {:ok, provider} <- native_orientation(Keyword.get(opts, :orientation_provider)) do
      decode(NIF.fit_sp3_ecef_orbit_parameters(product, sat, initial_state(opts), options, mode, provider))
    else
      {:error, _} = error -> decode(error)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :fit_sp3_ecef_orbit_parameters) |> decode()
  end

  @doc "Fit GCRF position observations and return both the fit and its unscaled formal covariance."
  @spec fit_inertial_orbit_parameters_with_formal_covariance(
          [InertialPositionSample.t()],
          OrbitScoring.satellite_id(),
          keyword()
        ) :: {:ok, FormalOrbitParameterFit.t()} | {:error, OrbitParameterFitError.t()}
  def fit_inertial_orbit_parameters_with_formal_covariance(samples, satellite, opts \\ []) do
    with {:ok, {fit, nil}} <-
           fit_inertial_orbit_parameters_with_formal_covariance_and_validity(samples, satellite, :strict, opts),
         do: {:ok, fit}
  end

  @doc """
  Fit GCRF position observations under an explicit UT1 policy and return the
  fit with its unscaled formal covariance and any departure.
  """
  @spec fit_inertial_orbit_parameters_with_formal_covariance_and_validity(
          [InertialPositionSample.t()],
          OrbitScoring.satellite_id(),
          validity(),
          keyword()
        ) :: {:ok, {FormalOrbitParameterFit.t(), departure()}} | {:error, OrbitParameterFitError.t()}
  @option_keys {[:initial_state, :options], error: :option_error}
  def fit_inertial_orbit_parameters_with_formal_covariance_and_validity(samples, satellite, mode, opts \\ []) do
    with {:ok, sat} <- OrbitScoring.native_satellite(satellite),
         {:ok, samples} <- OrbitScoring.convert_all(samples, &native_sample/1),
         {:ok, options} <- native_options(Keyword.get(opts, :options, %OrbitParameterFitOptions{})) do
      decode_formal(
        NIF.fit_inertial_orbit_parameters_with_formal_covariance(samples, sat, initial_state(opts), options, mode)
      )
    else
      {:error, _} = error -> decode(error)
    end
  rescue
    e in ErlangError ->
      NifCall.error(e, __STACKTRACE__, :fit_inertial_orbit_parameters_with_formal_covariance) |> decode()
  end

  @doc "Fit Earth-fixed SP3 positions and return both the fit and its unscaled formal covariance."
  @spec fit_sp3_ecef_orbit_parameters_with_formal_covariance(SP3.t(), OrbitScoring.satellite_id(), keyword()) ::
          {:ok, FormalOrbitParameterFit.t()} | {:error, OrbitParameterFitError.t()}
  def fit_sp3_ecef_orbit_parameters_with_formal_covariance(product, satellite, opts \\ []) do
    with {:ok, {fit, nil}} <-
           fit_sp3_ecef_orbit_parameters_with_formal_covariance_and_validity(product, satellite, :strict, opts),
         do: {:ok, fit}
  end

  @doc """
  Fit Earth-fixed SP3 positions under an explicit UT1 policy and return the fit
  with its unscaled formal covariance and any departure.
  """
  @spec fit_sp3_ecef_orbit_parameters_with_formal_covariance_and_validity(
          SP3.t(),
          OrbitScoring.satellite_id(),
          validity(),
          keyword()
        ) :: {:ok, {FormalOrbitParameterFit.t(), departure()}} | {:error, OrbitParameterFitError.t()}
  @option_keys {[:initial_state, :options, :orientation_provider], error: :option_error}
  def fit_sp3_ecef_orbit_parameters_with_formal_covariance_and_validity(
        %SP3{handle: product},
        satellite,
        mode,
        opts \\ []
      ) do
    with {:ok, sat} <- OrbitScoring.native_satellite(satellite),
         {:ok, options} <- native_options(Keyword.get(opts, :options, %OrbitParameterFitOptions{})),
         {:ok, provider} <- native_orientation(Keyword.get(opts, :orientation_provider)) do
      decode_formal(
        NIF.fit_sp3_ecef_orbit_parameters_with_formal_covariance(
          product,
          sat,
          initial_state(opts),
          options,
          mode,
          provider
        )
      )
    else
      {:error, _} = error -> decode(error)
    end
  rescue
    e in ErlangError ->
      NifCall.error(e, __STACKTRACE__, :fit_sp3_ecef_orbit_parameters_with_formal_covariance) |> decode()
  end

  defp native_orientation(nil), do: {:ok, nil}
  defp native_orientation(%Iers2010EarthOrientationProvider{handle: handle}), do: {:ok, handle}
  defp native_orientation(provider), do: invalid_option(:orientation_provider, provider)

  defp initial_state(opts) do
    case Keyword.get(opts, :initial_state) do
      nil -> nil
      state -> Analytic.native_state(state)
    end
  end

  defp native_sample(%InertialPositionSample{} = sample) do
    with {:ok, epoch} <- PreciseEphemerisSample.epoch_to_nif(sample.epoch) do
      {:ok, %{epoch: epoch, position_gcrf_m: Analytic.native_vector(sample.position_gcrf_m)}}
    end
  end

  defp native_options(%OrbitParameterFitOptions{} = opts) do
    with {:ok, selectors} <- native_force_tokens(opts.forces),
         {:ok, forces} <- Forces.native_models(opts.additional_forces),
         {:ok, drag} <- native_drag(opts.drag),
         {:ok, weather} <- native_handle(:space_weather, opts.space_weather, SpaceWeather),
         {:ok, context} <- native_handle(:propagation_context, opts.propagation_context, PropagationContext),
         {:ok, policy} <- native_policy(opts.space_weather_policy),
         {:ok, estimator} <- native_estimator(opts.estimator),
         {:ok, integration} <- native_integration(opts.integrator_options, opts.integrator) do
      {:ok,
       %{
         opts
         | forces: selectors,
           integrator_options: integration,
           additional_forces: forces,
           drag: drag,
           space_weather: weather,
           space_weather_policy: policy,
           propagation_context: context,
           observation_sigma_m: optional_float(opts.observation_sigma_m),
           convergence_threshold: optional_float(opts.convergence_threshold),
           max_condition_number:
             if(opts.max_condition_number == :infinity, do: :infinity, else: optional_float(opts.max_condition_number)),
           estimator: estimator
       }}
    end
  end

  defp native_options(options), do: invalid_option(:options, options)

  defp native_integration(nil, integrator) when integrator != :dp54, do: {:ok, nil}

  defp native_integration(%IntegratorOptions{} = options, integrator),
    do: {:ok, IntegratorOptions.with_integrator(options, integrator)}

  defp native_integration(options, integrator) do
    with {:ok, stated} <- IntegratorOptions.for_fit(options, NIF.orbit_parameter_fit_integration_defaults()),
         keys = [:abs_tol, :rel_tol, :min_step, :max_step, :initial_step],
         true <- Enum.all?(keys, &is_number(Map.fetch!(stated, &1))) do
      stated = IntegratorOptions.with_integrator(stated, integrator)
      {:ok, Enum.reduce(keys, stated, fn key, acc -> Map.update!(acc, key, &(&1 / 1.0)) end)}
    else
      _ -> invalid_option(:integrator_options, options)
    end
  end

  defp native_estimator(nil), do: {:ok, nil}
  defp native_estimator(:column_scaled), do: {:ok, :column_scaled}

  defp native_estimator({:normalized_qr, %NormalizedQrOptions{} = qr}) when is_map(qr.force_parameter_scales) do
    with {:ok, scales} <- native_force_parameter_scales(qr.force_parameter_scales),
         {:ok, pos_scale} <- require_float(:position_scale_m, qr.position_scale_m),
         {:ok, pos_tol} <- optional_checked_float(:position_tolerance_m, qr.position_tolerance_m),
         {:ok, qr_thresh} <- require_float(:qr_threshold, qr.qr_threshold),
         {:ok, cov_thresh} <- require_float(:covariance_threshold, qr.covariance_threshold),
         true <-
           (is_integer(qr.max_evaluations) and qr.max_evaluations >= 0) ||
             invalid_option(:max_evaluations, qr.max_evaluations) do
      {:ok,
       {:normalized_qr,
        %{
          position_scale_m: pos_scale,
          position_tolerance_m: pos_tol,
          force_parameter_scales: scales,
          qr_threshold: qr_thresh,
          covariance_threshold: cov_thresh,
          max_evaluations: qr.max_evaluations
        }}}
    end
  end

  defp native_estimator(other), do: invalid_option(:estimator, other)

  defp native_force_parameter_scales(scales) do
    Enum.reduce_while(scales, {:ok, []}, fn
      {name, value}, {:ok, acc} when is_binary(name) and is_number(value) ->
        {:cont, {:ok, [{name, value / 1.0} | acc]}}

      pair, _acc ->
        {:halt, invalid_option(:force_parameter_scales, pair)}
    end)
    |> case do
      {:ok, pairs} -> {:ok, Enum.reverse(pairs)}
      {:error, _} = err -> err
    end
  end

  defp require_float(_key, value) when is_number(value), do: {:ok, value / 1.0}
  defp require_float(key, value), do: invalid_option(key, value)

  defp optional_checked_float(_key, nil), do: {:ok, nil}
  defp optional_checked_float(_key, value) when is_number(value), do: {:ok, value / 1.0}
  defp optional_checked_float(key, value), do: invalid_option(key, value)

  defp native_force_tokens(nil), do: {:ok, nil}
  defp native_force_tokens(forces), do: Propagator.native_force_tokens(forces)

  defp native_drag(nil), do: {:ok, nil}

  defp native_drag(%Drag.Parameters{space_weather: %Drag.SpaceWeather{}} = drag), do: {:ok, Propagator.drag_map(drag)}

  defp native_drag(drag), do: invalid_option(:drag, drag)

  defp native_handle(_key, nil, _module), do: {:ok, nil}
  defp native_handle(_key, %module{handle: handle}, module), do: {:ok, handle}
  defp native_handle(key, value, _module), do: invalid_option(key, value)

  defp native_policy(nil), do: {:ok, nil}

  defp native_policy(policy) do
    with {:error, _} <- SpaceWeather.native_policy(policy), do: invalid_option(:space_weather_policy, policy)
  end

  defp invalid_option(key, value), do: {:error, {:invalid_input, {key, value}}}

  defp optional_float(nil), do: nil
  defp optional_float(value), do: value / 1.0

  defp decode({:error, _} = error), do: NifCall.decode(error, OrbitParameterFitError)

  defp decode({:ok, {fit, departure}}) do
    {:ok, {decode_fit(fit), departure}}
  end

  defp decode_formal({:error, _} = error), do: NifCall.decode(error, OrbitParameterFitError)

  defp decode_formal({:ok, {formal, departure}}) do
    fit = decode_fit(formal.fit)

    covariance =
      case formal.formal_covariance do
        nil -> nil
        cov -> struct!(FormalOrbitParameterCovariance, cov)
      end

    named_correlations =
      Map.new(Enum.zip(fit.parameter_names, formal.formal_named_correlations), fn {name, row} ->
        {name, Map.new(Enum.zip(fit.parameter_names, row))}
      end)

    {:ok,
     {%FormalOrbitParameterFit{
        fit: fit,
        evaluations: formal.evaluations,
        formal_covariance: covariance,
        formal_sigmas: formal.formal_sigmas,
        formal_named_correlations: named_correlations
      }, departure}}
  end

  defp decode_fit(fit) do
    struct!(OrbitParameterFit, %{
      fit
      | force_parameters: Enum.map(fit.force_parameters, &struct!(EstimatedForceParameter, &1)),
        named_force_parameters: Map.new(fit.named_force_parameters, &{&1.name, struct!(EstimatedForceParameter, &1)}),
        named_correlations:
          Map.new(Enum.zip(fit.parameter_names, fit.named_correlations), fn {name, row} ->
            {name, Map.new(Enum.zip(fit.parameter_names, row))}
          end),
        covariance: struct!(OrbitParameterCovariance, fit.covariance),
        residuals: Enum.map(fit.residuals, &struct!(OrbitRtnResidual, &1)),
        residual_stats: struct!(OrbitResidualStats, fit.residual_stats)
    })
  end

  defp option_error(reason) do
    {:error, error} = decode({:error, reason})
    error
  end
end

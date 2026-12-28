defmodule Sidereon.Propagator do
  @moduledoc """
  High-precision numerical orbit propagation.

  Adaptive propagation defaults to Dormand–Prince 8(5,3) (DP853).
  """

  use Sidereon.Validation.OptionKeys

  alias __MODULE__.CovarianceEphemeris
  alias __MODULE__.DenseOutput
  alias __MODULE__.IntegratorOptions
  alias __MODULE__.PropagationResult
  alias Sidereon.Covariance
  alias Sidereon.Drag.Parameters
  alias Sidereon.Forces
  alias Sidereon.Forces.EarthRadiationPressure
  alias Sidereon.Forces.SolarRadiationPressure
  alias Sidereon.GNSS.Ionosphere.Numeric
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Propagator.Analytic
  alias Sidereon.Propagator.PropagationContext
  alias Sidereon.SpaceWeather
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.OptionKeys

  @type vec3 :: {float(), float(), float()}
  @type state :: {r :: vec3(), v :: vec3()}
  @type covariance_node :: %{
          state: %{epoch_tdb_seconds: float(), position_km: vec3(), velocity_km_s: vec3()},
          covariance: [[float()]],
          frame: String.t()
        }

  @step_keys [:abs_tol, :rel_tol, :tolerance, :initial_step, :min_step, :max_step, :max_steps]
  @force_model_keys [:force_model]
  @trajectory_keys [
                     :forces,
                     :additional_forces,
                     :context,
                     :de_ephemeris,
                     :drag,
                     :space_weather_table,
                     :space_weather_policy,
                     :mu_km3_s2,
                     :integrator,
                     :integration
                   ] ++ @step_keys ++ @force_model_keys
  @covariance_keys [
                     :epoch_tdb_seconds,
                     :input_frame,
                     :output_frame,
                     :process_noise,
                     :forces,
                     :mu_km3_s2,
                     :integrator,
                     :dense_output
                   ] ++ @step_keys ++ @force_model_keys

  @doc """
  Propagate by `dt` seconds. The default is adaptive Dormand–Prince 8(5,3).

  ## Options
    * `:tolerance` - integration tolerance: the absolute tolerance, and with
      `integrator: :dp54` also the relative one (default: 1.0e-9 km absolute,
      1.0e-12 relative)
    * `:abs_tol`, `:rel_tol` - the absolute and the relative tolerance singly;
      each takes precedence over `:tolerance`
    * `:initial_step`, `:min_step`, `:max_step` - step sizes in seconds
    * `:max_steps` - largest number of steps
    * `:integrator` - `:dp54` or `:rk4`. Left out, Dormand–Prince 8(5,3) runs, which
      derives its relative tolerances from the absolute one and selects its first
      step itself. With it, `:rel_tol` and `:initial_step` are refused where they
      differ from the default, and RK4, which has a fixed step, refuses `:abs_tol`,
      `:rel_tol`, `:min_step` and `:max_step`
    * `:forces` - List of active force models: `[:twobody, :j2]`,
      `[:composite, :j2_j6, :third_body, {:srp, cr, area_to_mass_m2_kg}, :relativity]`,
      `[:composite, {:geopotential, degree, order}]`,
      `[:composite, :solid_earth_tide, :solid_earth_pole_tide]`,
      or `[:earth_phase_a]` (default: `[:twobody]`)
    * `:mu_km3_s2` - the gravitational parameter of the Earth in km³/s² for
      `[:twobody]` and `[:twobody, :j2]`, whose own value applies without it. The
      terms of the other models belong to one parameter, so beside them it gives
      `{:error, {:incompatible_options, [:forces, :mu_km3_s2]}}`
    * `:drag` - optional `%Sidereon.Drag.Parameters{}` drag model
    * `:space_weather_table` - optional `%Sidereon.SpaceWeather{}` used with `:drag`
    * `:space_weather_policy` - the `Sidereon.SpaceWeather.Policy` (or keyword
      list) the table is read under; without it the default policy, which
      refuses Ap values the file does not state and rows with no flux
      observation. It is refused without a table
    * `:epoch_tdb_seconds` - epoch of the state in TDB seconds since J2000,
      required: third bodies, tides, the rotation of the Earth and a space weather
      table depend on it. Without it the call returns
      `{:error, {:missing_field, :epoch_tdb_seconds}}`

  `:forces` selects the model and only the final state is returned, so
  `:force_model` and `:dense_output` give `{:error, {:unsupported_option, key}}`. An unknown option or a value that an
  option cannot take gives `{:error, {:invalid_option, key}}`, and a setting that the
  core refuses, such as `:rel_tol` without DP54, `{:error, {:invalid_input, reason}}`.
  """
  @spec propagate(state(), number(), keyword()) :: {:ok, state()} | {:error, any()}
  @option_keys [
                 :forces,
                 :mu_km3_s2,
                 :drag,
                 :space_weather_table,
                 :space_weather_policy,
                 :epoch_tdb_seconds,
                 :integrator,
                 :dense_output
               ] ++ @step_keys ++ @force_model_keys
  def propagate({r, v}, dt, opts \\ []) do
    with :ok <- supported(opts, @force_model_keys ++ [:dense_output]),
         {:ok, position} <- Numbers.finite_vec3(r, on_error: fn _ -> {:invalid_input, :position_km} end),
         {:ok, velocity} <- Numbers.finite_vec3(v, on_error: fn _ -> {:invalid_input, :velocity_km_s} end),
         {:ok, dt} <- Numbers.finite_float(dt, on_error: fn _ -> {:invalid_input, :dt_seconds} end),
         {:ok, epoch} <- state_epoch(opts),
         {:ok, options} <- relative_options(opts) do
      NIF.propagate_relative({epoch, position, velocity}, dt, options)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :propagate_relative)
  end

  defp relative_options(opts) do
    case {Keyword.get(opts, :drag), Keyword.get(opts, :space_weather_table)} do
      {nil, %SpaceWeather{}} ->
        {:error, :space_weather_source_without_drag}

      {drag, _table} when not (is_nil(drag) or is_struct(drag, Parameters)) ->
        {:error, {:invalid_option, :drag}}

      {_drag, table} when not (is_nil(table) or is_struct(table, SpaceWeather)) ->
        {:error, {:invalid_option, :space_weather_table}}

      {_drag, _table} ->
        with {:ok, forces} <- force_tokens(opts),
             {:ok, integrator} <- integrator_option(opts),
             {:ok, integration} <- IntegratorOptions.with_stated(IntegratorOptions.default(), opts),
             {:ok, policy} <- space_weather_policy(opts),
             {:ok, mu} <- central_mu(opts) do
          {:ok,
           builtin_options(
             opts,
             {forces, mu},
             integrator,
             IntegratorOptions.with_integrator(integration, opts[:integrator]),
             policy
           )}
        end
    end
  end

  # `nil` is no choice, as for a state that leaves the integrator to the method.
  defp integrator_option(opts) do
    case Keyword.get(opts, :integrator) do
      nil -> {:ok, :dp54}
      integrator when integrator in [:dp54, :rk4] -> {:ok, integrator}
      _other -> {:error, {:invalid_option, :integrator}}
    end
  end

  defp central_mu(opts) do
    case Keyword.get(opts, :mu_km3_s2) do
      nil ->
        {:ok, nil}

      value ->
        case Numbers.finite_float(value) do
          {:ok, mu} when mu > 0.0 -> {:ok, mu}
          _other -> {:error, {:invalid_option, :mu_km3_s2}}
        end
    end
  end

  # The epoch of a state cannot be guessed.
  defp state_epoch(opts) do
    case Keyword.fetch(opts, :epoch_tdb_seconds) do
      {:ok, value} -> Numbers.finite_float(value, on_error: fn _ -> {:invalid_option, :epoch_tdb_seconds} end)
      :error -> {:error, {:missing_field, :epoch_tdb_seconds}}
    end
  end

  defp supported(opts, unsupported) do
    case Enum.find(Keyword.keys(opts), &(&1 in unsupported)) do
      nil -> :ok
      key -> {:error, {:unsupported_option, key}}
    end
  end

  @doc """
  Propagate a Cartesian state and its 6x6 covariance to requested TDB epochs.

  `initial_state` is `{position_km, velocity_km_s}`. The option
  `:epoch_tdb_seconds`, the epoch of that state in TDB seconds since J2000, is
  required; without it the call returns
  `{:error, {:missing_field, :epoch_tdb_seconds}}`. `epochs_tdb_seconds` are
  absolute TDB seconds in the same scale. The
  `:forces` option selects the built-in forces, including `:twobody_j2` for
  two-body gravity with J2.
  Select `:dp54` or `:rk4` with `:integrator`. The default is DP853.
  `:tolerance`, `:abs_tol`, `:rel_tol`, `:initial_step`, `:min_step`, `:max_step`
  and `:max_steps` are those of `propagate/3`, with the same refusals.

  `:mu_km3_s2` is that of `propagate/3`. `:forces` selects the model, so
  `:force_model` gives `{:error, {:unsupported_option, :force_model}}`.
  `covariance_ephemeris/4` also gives the covariance between two epochs.
  """
  @spec propagate_covariance(state(), [[number()]], [number()], keyword()) ::
          {:ok, [covariance_node()]} | {:error, term()}
  @option_keys @covariance_keys
  def propagate_covariance({r, v}, covariance, epochs_tdb_seconds, opts \\ [])
      when is_list(covariance) and is_list(epochs_tdb_seconds) do
    with :ok <- supported(opts, @force_model_keys),
         {:ok, initial_epoch} <- state_epoch(opts),
         {:ok, forces} <- force_tokens(opts),
         {:ok, options} <- covariance_options(opts, forces) do
      NIF.propagate_covariance(
        {initial_epoch, vec3(r), vec3(v)},
        rows(covariance),
        Enum.map(epochs_tdb_seconds, &(&1 / 1.0)),
        options
      )
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :propagate_covariance)
  end

  defp space_weather_policy(opts) do
    case {Keyword.get(opts, :space_weather_policy), Keyword.get(opts, :space_weather_table)} do
      {nil, _table} -> {:ok, nil}
      {_policy, nil} -> {:error, {:invalid_option, :space_weather_policy}}
      {policy, _table} -> SpaceWeather.native_policy(policy)
    end
  end

  @doc false
  @spec drag_map(Parameters.t()) :: map()
  def drag_map(%Parameters{} = drag) do
    %{
      bc_factor_m2_kg: drag.bc_factor_m2_kg,
      f107: drag.space_weather.f107,
      f107a: drag.space_weather.f107a,
      ap: drag.space_weather.ap,
      cutoff_altitude_km: drag.cutoff_altitude_km
    }
  end

  defp covariance_options(opts, forces) do
    defaults = NIF.integration_defaults()

    with {:ok, settings} <- IntegratorOptions.with_stated(defaults, opts),
         {:ok, mu} <- central_mu(opts),
         {:ok, noise} <- Covariance.process_noise_term(Keyword.get(opts, :process_noise, :none)) do
      {:ok,
       settings
       |> Map.delete(:method)
       |> Map.merge(%{
         input_frame: frame(Keyword.get(opts, :input_frame, :inertial)),
         output_frame: frame(Keyword.get(opts, :output_frame, :inertial)),
         process_noise: noise,
         forces: forces,
         mu_km3_s2: mu,
         integrator: Keyword.get(opts, :integrator, defaults.method) |> to_string()
       })}
    end
  end

  defp frame(:eci), do: "inertial"
  defp frame(:inertial), do: "inertial"
  defp frame(:rtn), do: "rtn"
  defp frame(value) when is_binary(value), do: value

  @doc false
  @spec force_token(term()) :: String.t()
  def force_token({:srp, cr, area_to_mass_m2_kg}) when is_number(cr) and is_number(area_to_mass_m2_kg) do
    "srp:#{cr / 1.0}:#{area_to_mass_m2_kg / 1.0}"
  end

  def force_token(%SolarRadiationPressure{} = model) do
    "srp:#{model.cr}:#{model.area_to_mass_m2_kg}:#{model.shadow_function}:#{model.earth_shadow_model}:#{model.moon_eclipse_enabled}"
  end

  def force_token(%EarthRadiationPressure{} = model) do
    "earth_radiation_pressure:#{model.cr}:#{model.area_to_mass_m2_kg}:#{model.moon_eclipse_enabled}"
  end

  def force_token({:geopotential, degree, order}) when is_integer(degree) and is_integer(order) do
    "geopotential:#{degree}:#{order}"
  end

  def force_token({:spherical_harmonic, degree, order}) when is_integer(degree) and is_integer(order) do
    "spherical_harmonic:#{degree}:#{order}"
  end

  def force_token({:egm96, degree, order}) when is_integer(degree) and is_integer(order) do
    "egm96:#{degree}:#{order}"
  end

  def force_token({:earth_phase_b, degree, order}) when is_integer(degree) and is_integer(order) do
    "earth_phase_b:#{degree}:#{order}"
  end

  def force_token(:solid_earth_tide), do: "solid_earth_tide"

  def force_token({:solid_earth_tide, tide_system}) when tide_system in [:tide_free, :zero_tide, :mean_tide],
    do: "solid_earth_tide:#{tide_system}"

  def force_token(:solid_earth_pole_tide), do: "solid_earth_pole_tide"

  def force_token(value), do: to_string(value)

  defp rows(matrix), do: Enum.map(matrix, fn row -> Enum.map(row, &(&1 / 1.0)) end)
  defp vec3({x, y, z}), do: {x / 1.0, y / 1.0, z / 1.0}

  defmodule IntegrationMethod do
    @moduledoc "Numerical integration method selector for `Sidereon.Propagator.IntegratorOptions`."
    @typedoc """
    With `:automatic`, adaptive propagation uses Dormand–Prince 8(5,3),
    fixed-step propagation uses RK4 and fits use the estimator's default.
    """
    @type t :: :automatic | :runge_kutta_4 | :dormand_prince_54 | :dormand_prince_853
  end

  defmodule IntegratorOptions do
    @moduledoc """
    Step and error controls for numerical propagation. This struct compares by value.

    The method that runs refuses a control that it does not read, by name, where it
    differs from the default: Dormand–Prince 8(5,3) `rel_tol` and `initial_step`, RK4
    `abs_tol`, `rel_tol`, `min_step` and `max_step`. Dormand–Prince 5(4) reads all.
    With `dense_output` the accepted steps are returned; only Dormand–Prince 5(4)
    also gives a continuous solution.
    """
    alias Sidereon.NIF
    alias Sidereon.Propagator.IntegrationMethod

    @enforce_keys [:abs_tol, :rel_tol, :min_step, :max_step, :initial_step, :max_steps]
    defstruct [
      :abs_tol,
      :rel_tol,
      :min_step,
      :max_step,
      :initial_step,
      :max_steps,
      dense_output: false,
      method: :automatic
    ]

    @type t :: %__MODULE__{
            abs_tol: float(),
            rel_tol: float(),
            min_step: float(),
            max_step: float(),
            initial_step: float(),
            max_steps: non_neg_integer(),
            dense_output: boolean(),
            method: IntegrationMethod.t() | nil
          }

    @doc "Return the default numerical integration settings."
    @spec default() :: t()
    def default, do: struct!(__MODULE__, NIF.integration_defaults())

    # Settings for a fit: a struct states every one of them, a keyword list only
    # those it holds, and the others keep `defaults`, the fit's own.
    @doc false
    @spec for_fit(t() | keyword() | nil, map()) :: {:ok, t()} | :error
    def for_fit(nil, defaults), do: {:ok, struct!(__MODULE__, defaults)}
    def for_fit(%__MODULE__{} = options, _defaults), do: {:ok, options}

    def for_fit(options, defaults) when is_list(options) do
      if Keyword.keyword?(options) and Enum.all?(options, fn {key, _value} -> is_map_key(defaults, key) end),
        do: {:ok, __MODULE__ |> struct!(defaults) |> struct!(OptionKeys.stated(options))},
        else: :error
    end

    def for_fit(_options, _defaults), do: :error

    # Lays the settings that `opts` state singly over `base`. `:tolerance` sets the
    # absolute tolerance and with DP54, which alone reads it, the relative one;
    # `:abs_tol` or `:rel_tol` beside it sets its own.
    @doc false
    @spec with_stated(t() | map(), keyword()) :: {:ok, t() | map()} | {:error, {:invalid_option, atom()}}
    def with_stated(base, opts) do
      Enum.reduce_while(
        [
          {:tolerance, if(dormand_prince_54?(base, opts), do: [:abs_tol, :rel_tol], else: [:abs_tol])},
          {:abs_tol, [:abs_tol]},
          {:rel_tol, [:rel_tol]},
          {:min_step, [:min_step]},
          {:max_step, [:max_step]},
          {:initial_step, [:initial_step]},
          {:max_steps, [:max_steps]},
          {:dense_output, [:dense_output]}
        ],
        {:ok, base},
        fn {key, fields}, {:ok, settings} ->
          with {:ok, stated} <- Keyword.fetch(opts, key),
               {:ok, value} <- setting(key, stated) do
            {:cont, {:ok, Enum.reduce(fields, settings, &Map.replace!(&2, &1, value))}}
          else
            :error -> {:cont, {:ok, settings}}
            {:error, _} = error -> {:halt, error}
          end
        end
      )
    end

    defp dormand_prince_54?(%{method: method}, opts),
      do: method == :dormand_prince_54 or (method in [nil, :automatic] and opts[:integrator] in [:dp54, "dp54"])

    defp setting(:max_steps, value),
      do: Numbers.integer(value, :u32, on_error: fn _ -> {:invalid_option, :max_steps} end)

    defp setting(:dense_output, value) when is_boolean(value), do: {:ok, value}
    defp setting(:dense_output, _value), do: {:error, {:invalid_option, :dense_output}}
    defp setting(key, value), do: Numbers.finite_float(value, on_error: fn _ -> {:invalid_option, key} end)

    # A stated DP54 is the method unless the options name another one. RK4 needs
    # no method: the core takes it from the integrator.
    @doc false
    @spec with_integrator(t(), atom()) :: t()
    def with_integrator(%{method: method} = options, :dp54) when method in [:automatic, nil],
      do: %{options | method: :dormand_prince_54}

    def with_integrator(options, _integrator), do: options
  end

  defmodule VariationalEpoch do
    @moduledoc "A TDB epoch and its elapsed TT since the initial epoch. This struct compares by value."
    alias Sidereon.NIF

    @enforce_keys [:tdb_j2000_s, :elapsed_tt_s]
    defstruct [:tdb_j2000_s, :elapsed_tt_s]
    @type t :: %__MODULE__{tdb_j2000_s: float(), elapsed_tt_s: float()}

    @doc "Resolve elapsed TT from an initial and a requested TDB epoch."
    @spec from_tdb_seconds(number(), number()) :: t()
    def from_tdb_seconds(initial_tdb_j2000_s, tdb_j2000_s) do
      struct!(__MODULE__, NIF.variational_epoch_from_tdb_seconds(initial_tdb_j2000_s / 1.0, tdb_j2000_s / 1.0))
    end
  end

  defmodule VariationalEquations do
    @moduledoc """
    A force model, its parameter values, and zero-based indices of the parameters whose
    sensitivity columns are requested.
    """
    alias Sidereon.Forces

    @enforce_keys [:force, :parameters, :sensitivity_parameters]
    defstruct [:force, :parameters, :sensitivity_parameters]
    @type t :: %__MODULE__{force: Forces.model(), parameters: [number()], sensitivity_parameters: [non_neg_integer()]}
  end

  defmodule VariationalState do
    @moduledoc "A propagated state and row-major state transition and sensitivity matrices. This struct compares by value."
    @enforce_keys [:state, :state_transition, :sensitivity]
    defstruct [:state, :state_transition, :sensitivity]
    @type t :: %__MODULE__{state: Analytic.state(), state_transition: [[float()]], sensitivity: [[float()]]}
  end

  @doc """
  Propagate an inertial state to absolute TDB epochs, integrating over TT.

  The :forces list selects the built-in configuration. The :additional_forces
  list accepts the same force objects as an orbit parameter fit. The additional
  forces are evaluated in list order after the built-in configuration and drag.
  Without an explicit selection, propagation uses DP853. Set
  `integrator: :dp54` for DP54 or `integrator: :rk4` for RK4.
  A specific method set on the `IntegratorOptions` under `:integration`
  takes precedence.
  `:integration` states all step and error controls. `:tolerance`, `:abs_tol`,
  `:rel_tol`, `:initial_step`, `:min_step`, `:max_step` and `:max_steps` state
  them singly, as in `propagate/3`, and the others keep their defaults. Beside
  `:integration` they are refused with a `PropagationError` of kind
  `:incompatible_options`.
  Set :drag and
  :space_weather_table for atmospheric drag or :de_ephemeris for Sun and Moon positions.
  Any tide model in :forces or :additional_forces requires an explicit :context
  with a body-fixed frame provider.
  `:mu_km3_s2` is that of `propagate/3`; beside a model other than `[:twobody]` and
  `[:twobody, :j2]` it is refused with a `PropagationError` of kind `:incompatible_options`.
  """
  @spec propagate_state(Analytic.state(), [number()], keyword()) ::
          {:ok, [Analytic.state()]} | {:error, Forces.PropagationError.t()}
  @option_keys {@trajectory_keys, error: :option_error}
  def propagate_state(initial, epochs_tdb_seconds, opts \\ []) do
    with {:ok, options} <- trajectory_options(opts) do
      NIF.propagate_state_nodes(
        Analytic.native_state(initial),
        Forces.floats(epochs_tdb_seconds),
        options
      )
      |> Forces.decode()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :propagate_state_nodes) |> Forces.decode()
  end

  defmodule DenseOutput do
    @moduledoc "Continuous GCRF position and velocity from the accepted steps of a DP5(4) integration arc."

    alias Sidereon.Propagator.DenseOutputError

    @enforce_keys [:handle]
    defstruct [:handle]
    @opaque t :: %__MODULE__{handle: reference()}

    @doc "Evaluate the GCRF state at an absolute TDB epoch within the integration arc."
    @spec eval(t(), number()) :: {:ok, Analytic.state()} | {:error, DenseOutputError.t()}
    def eval(%__MODULE__{handle: handle}, epoch) do
      case Numeric.float(epoch) do
        {:ok, epoch} ->
          case NIF.dense_output_eval(handle, epoch) do
            {:ok, _} = result -> result
            {:error, fields} -> {:error, struct!(DenseOutputError, fields)}
          end

        {:out_of_range, _} ->
          {:error,
           struct!(DenseOutputError,
             kind: :non_finite_epoch,
             detail: %{},
             message: "Dense output epoch is out of range"
           )}

        :not_a_number ->
          {:error,
           struct!(DenseOutputError, kind: :invalid_epoch, detail: %{}, message: "Dense output epoch must be a number")}
      end
    end

    @doc "Return the earliest and latest covered TDB epochs, or nil for an empty arc."
    @spec coverage(t()) :: {float(), float()} | nil
    def coverage(%__MODULE__{handle: handle}), do: NIF.dense_output_coverage(handle)
  end

  defmodule DenseOutputError do
    @moduledoc "A refusal from continuous numerical output with the epoch and range details when available."
    defstruct [:kind, :detail, :message]
    @type t :: %__MODULE__{kind: atom(), detail: map(), message: String.t()}

    defimpl String.Chars do
      def to_string(error), do: error.message
    end
  end

  defmodule PropagationStats do
    @moduledoc "Accepted steps, rejected attempts and derivative evaluations. This struct compares by value."

    @enforce_keys [:accepted_steps, :rejected_steps, :evaluations]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            accepted_steps: non_neg_integer(),
            rejected_steps: non_neg_integer(),
            evaluations: non_neg_integer()
          }
  end

  defmodule PropagationResult do
    @moduledoc """
    Final state, emitted points in integration order, work counters, optional continuous output,
    and any UT1 coverage departure. Event records are empty for the built-in integrators.
    """

    alias Sidereon.Propagator.DenseOutput
    alias Sidereon.Propagator.PropagationStats

    @enforce_keys [:final_state, :points, :events, :stats, :dense, :ut1_degraded]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            final_state: Analytic.state(),
            points: [Analytic.state()],
            events: [],
            stats: PropagationStats.t(),
            dense: DenseOutput.t() | nil,
            ut1_degraded: atom() | nil
          }
  end

  @doc """
  Propagate a GCRF state to an absolute TDB epoch and return the full integration result.

  Use the same options as propagate_state/3, including a :context with a
  body-fixed frame provider for tide forces. To retain a continuous interpolant,
  set `dense_output: true` in the `IntegratorOptions` passed under
  `:integration`, or as an option of its own, together with `integrator: :dp54` or the method
  `:dormand_prince_54`. The option does not change the integrator: the automatic
  selection stays DP853, stated or not. Its accepted steps are returned in `points`
  and `dense` is `nil`, as with RK4: select DP54 for a continuous solution.
  """
  @spec propagate_to_with_context(Analytic.state(), number(), keyword()) ::
          {:ok, PropagationResult.t()} | {:error, Forces.PropagationError.t()}
  @option_keys {[:dense_output | @trajectory_keys], error: :option_error}
  def propagate_to_with_context(initial, target_tdb_seconds, opts \\ []) do
    with {:ok, options} <- trajectory_options(opts),
         {:ok, result} <-
           initial
           |> Analytic.native_state()
           |> NIF.propagate_to_with_context(target_tdb_seconds / 1.0, options)
           |> Forces.decode() do
      dense = if result.dense, do: %DenseOutput{handle: result.dense}
      stats = struct!(__MODULE__.PropagationStats, result.stats)
      {:ok, struct!(PropagationResult, %{result | dense: dense, stats: stats})}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :propagate_to_with_context) |> Forces.decode()
  end

  defp trajectory_options(opts) do
    with :ok <- supported_options(opts, @force_model_keys),
         {:ok, forces} <- native_force_tokens(Keyword.get(opts, :forces, [:twobody])),
         {:ok, additional} <- Forces.native_models(Keyword.get(opts, :additional_forces, [])),
         {:ok, propagation} <- builtin_propagation_options(opts, forces) do
      {:ok,
       %{
         propagation: propagation,
         context: Forces.native_context(opts),
         additional_forces: additional
       }}
    end
  end

  defp force_tokens(opts), do: opts |> Keyword.get(:forces, [:twobody]) |> force_option_tokens()

  # The native tokens of a stated `:forces`.
  @doc false
  @spec force_option_tokens(term()) :: {:ok, [String.t()]} | {:error, {:invalid_option, :forces}}
  def force_option_tokens(forces) when is_list(forces) do
    {:ok, Enum.map(forces, &force_token/1)}
  rescue
    _ in [ArgumentError, ArithmeticError, Protocol.UndefinedError] -> {:error, {:invalid_option, :forces}}
  end

  def force_option_tokens(_other), do: {:error, {:invalid_option, :forces}}

  @doc false
  @spec native_force_tokens(term()) :: {:ok, [String.t()]} | {:error, Forces.PropagationError.t()}
  def native_force_tokens(selectors) when is_list(selectors) do
    {:ok, Enum.map(selectors, &native_force_token/1)}
  end

  def native_force_tokens(selectors), do: Forces.decode({:error, {:invalid_input, {:forces, selectors}}})

  defp native_force_token(selector) do
    force_token(selector)
  rescue
    _ in [ArgumentError, ArithmeticError, Protocol.UndefinedError] -> inspect(selector)
  end

  defp supported_options(opts, unsupported) do
    with {:error, _} = error <- supported(opts, unsupported), do: Forces.decode(error)
  end

  defp option_error(reason), do: Forces.option_error(reason)

  @doc """
  Integrate an inertial state, its state transition matrix and its force parameter sensitivities.

  Both matrices are relative to the initial epoch and returned in row-major order.
  The :integrator, :integration, :context and :de_ephemeris options configure the calculation.
  The step and error controls of `propagate_state/3` may be stated singly here too.
  """
  @spec propagate_variational(Analytic.state(), [VariationalEpoch.t()], VariationalEquations.t(), keyword()) ::
          {:ok, [VariationalState.t()]} | {:error, Forces.PropagationError.t()}
  @option_keys {[:context, :de_ephemeris, :integration, :integrator] ++ @step_keys, error: :option_error}
  def propagate_variational(initial, epochs, %VariationalEquations{} = equations, opts \\ []) do
    with {:ok, integration} <- integration_options(opts),
         {:ok, force} <- Forces.native_model(equations.force),
         {:ok, states} <-
           NIF.propagate_variational_states(
             Analytic.native_state(initial),
             epochs,
             %{equations | force: force, parameters: Forces.floats(equations.parameters)},
             Keyword.get(opts, :integrator, :dp54),
             integration,
             Forces.native_context(opts)
           )
           |> Forces.decode() do
      {:ok, Enum.map(states, &struct!(VariationalState, &1))}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :propagate_variational_states) |> Forces.decode()
  end

  @doc """
  Propagate a state and covariance to absolute TDB epochs with shared orientation and ephemeris inputs.
  `:epoch_tdb_seconds`, the epoch of the state, is required as in `propagate_covariance/4`.
  A covariance with dimensions other than 6×6 returns a `PropagationError` of kind `:invalid_dimensions`.
  """
  @spec propagate_covariance_with_context(state(), [[number()]], [number()], PropagationContext.t(), keyword()) ::
          {:ok, [covariance_node()]} | {:error, Forces.PropagationError.t()}
  @option_keys {@covariance_keys, error: :option_error}
  def propagate_covariance_with_context({r, v}, covariance, epochs, %PropagationContext{handle: context}, opts \\ []) do
    with :ok <- supported_options(opts, @force_model_keys),
         {:ok, forces} <- native_force_tokens(Keyword.get(opts, :forces, [:twobody])),
         {:ok, initial_epoch} <- opts |> state_epoch() |> decode_refusal(),
         {:ok, options} <- opts |> covariance_options(forces) |> decode_refusal() do
      NIF.propagate_covariance_with_context(
        {initial_epoch, vec3(r), vec3(v)},
        rows(covariance),
        Forces.floats(epochs),
        options,
        context
      )
      |> Forces.decode()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :propagate_covariance_with_context) |> Forces.decode()
  end

  defmodule CovarianceEphemeris do
    @moduledoc "The covariances of a propagation at its epochs and at any epoch between two of them."

    alias Sidereon.Forces
    alias Sidereon.NIF
    alias Sidereon.Propagator

    @enforce_keys [:handle, :nodes]
    defstruct [:handle, :nodes]
    @type t :: %__MODULE__{handle: reference(), nodes: [Propagator.covariance_node()]}

    @doc """
    Return the covariance at a TDB epoch in seconds since J2000.

    Between two nodes the covariance is interpolated so that it stays positive
    semidefinite. An epoch outside the nodes is refused.
    """
    @spec covariance_at(t(), number()) :: {:ok, [[float()]]} | {:error, Forces.PropagationError.t()}
    def covariance_at(%__MODULE__{handle: handle}, epoch_tdb_seconds) do
      with {:ok, epoch} <-
             Numbers.finite_float(epoch_tdb_seconds, on_error: fn _ -> {:invalid_input, :epoch_tdb_seconds} end) do
        NIF.covariance_ephemeris_at(handle, epoch)
      end
      |> Forces.decode()
    end
  end

  @doc """
  Propagate a covariance as `propagate_covariance/4` does and keep it for epochs in between.

  Takes the options of `propagate_covariance/4`, and with `:context` a
  `Sidereon.Propagator.PropagationContext` as in
  `propagate_covariance_with_context/5`. `CovarianceEphemeris.covariance_at/2`
  gives the covariance at an epoch between two of the requested ones.
  """
  @spec covariance_ephemeris(state(), [[number()]], [number()], keyword()) ::
          {:ok, CovarianceEphemeris.t()} | {:error, Forces.PropagationError.t()}
  @option_keys {[:context | @covariance_keys], error: :option_error}
  def covariance_ephemeris({r, v}, covariance, epochs, opts \\ []) do
    with :ok <- supported_options(opts, @force_model_keys),
         {:ok, context} <- context_handle(opts[:context]),
         {:ok, forces} <- native_force_tokens(Keyword.get(opts, :forces, [:twobody])),
         {:ok, initial_epoch} <- opts |> state_epoch() |> decode_refusal(),
         {:ok, options} <- opts |> covariance_options(forces) |> decode_refusal(),
         {:ok, {handle, nodes}} <-
           {initial_epoch, vec3(r), vec3(v)}
           |> NIF.covariance_ephemeris(rows(covariance), Forces.floats(epochs), options, context)
           |> Forces.decode() do
      {:ok, %CovarianceEphemeris{handle: handle, nodes: nodes}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :covariance_ephemeris) |> Forces.decode()
  end

  defp context_handle(nil), do: {:ok, nil}
  defp context_handle(%PropagationContext{handle: handle}), do: {:ok, handle}
  defp context_handle(_other), do: Forces.decode({:error, {:invalid_option, :context}})

  @doc """
  Propagate an inertial state and covariance across a relative span in seconds.
  Use :forces for built-in gravity and perturbations, the step and error controls of
  `propagate_state/3` for the integration,
  and the context argument for Earth orientation and JPL DE ephemerides.
  A covariance with dimensions other than 6×6 returns a `PropagationError` of kind `:invalid_dimensions`.
  """
  @spec propagate_state_with_covariance_with_context(
          Analytic.state(),
          [[number()]],
          number(),
          PropagationContext.t(),
          keyword()
        ) ::
          {:ok, {Analytic.state(), [[float()]]}} | {:error, Forces.PropagationError.t()}
  @option_keys {@trajectory_keys, error: :option_error}
  def propagate_state_with_covariance_with_context(
        initial,
        covariance,
        span,
        %PropagationContext{handle: context},
        opts \\ []
      ) do
    with :ok <- supported_options(opts, @force_model_keys ++ [:additional_forces, :de_ephemeris, :context]),
         {:ok, forces} <- native_force_tokens(Keyword.get(opts, :forces, [:twobody])),
         {:ok, options} <- builtin_propagation_options(opts, forces) do
      NIF.propagate_state_with_covariance_with_context(
        Analytic.native_state(initial),
        rows(covariance),
        span / 1.0,
        options,
        context
      )
      |> Forces.decode()
    end
  rescue
    e in ErlangError ->
      NifCall.error(e, __STACKTRACE__, :propagate_state_with_covariance_with_context) |> Forces.decode()
  end

  @doc """
  Evaluate the numerical state transition matrix at an absolute TDB epoch.
  Use :forces for built-in gravity and perturbations, the step and error controls of
  `propagate_state/3` for the integration,
  and the context argument for Earth orientation and JPL DE ephemerides.
  """
  @spec state_transition_matrix_to_with_context(Analytic.state(), number(), PropagationContext.t(), keyword()) ::
          {:ok, [[float()]]} | {:error, Forces.PropagationError.t()}
  @option_keys {@trajectory_keys, error: :option_error}
  def state_transition_matrix_to_with_context(initial, epoch, %PropagationContext{handle: context}, opts \\ []) do
    with :ok <- supported_options(opts, @force_model_keys ++ [:additional_forces, :de_ephemeris, :context]),
         {:ok, forces} <- native_force_tokens(Keyword.get(opts, :forces, [:twobody])),
         {:ok, options} <- builtin_propagation_options(opts, forces) do
      NIF.state_transition_matrix_to_with_context(
        Analytic.native_state(initial),
        epoch / 1.0,
        options,
        context
      )
      |> Forces.decode()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :state_transition_matrix_to_with_context) |> Forces.decode()
  end

  defp builtin_propagation_options(opts, forces) do
    with {:ok, integration} <- integration_options(opts),
         {:ok, mu} <- opts |> central_mu() |> decode_refusal(),
         {:ok, policy} <- opts |> space_weather_policy() |> decode_refusal() do
      {:ok, builtin_options(opts, {forces, mu}, Keyword.get(opts, :integrator, :dp54), integration, policy)}
    end
  end

  defp builtin_options(opts, {forces, mu}, integrator, integration, policy) do
    drag = Keyword.get(opts, :drag)
    table = Keyword.get(opts, :space_weather_table)

    %{
      forces: forces,
      mu_km3_s2: mu,
      integrator: integrator,
      integration: integration,
      drag: if(drag, do: drag_map(drag)),
      space_weather: if(table, do: table.handle),
      space_weather_policy: policy
    }
  end

  defp integration_options(opts) do
    single = Enum.find([:dense_output | @step_keys], &(opts[&1] != nil))

    with {:ok, settings} <- whole_integration(opts[:integration], single),
         {:ok, settings} <- IntegratorOptions.with_stated(settings, opts) do
      {:ok, IntegratorOptions.with_integrator(settings, Keyword.get(opts, :integrator))}
    else
      error -> Forces.decode(error)
    end
  end

  # `:integration` states every control, so a single one beside it has no place.
  defp whole_integration(nil, _single), do: {:ok, IntegratorOptions.default()}

  defp whole_integration(integration, nil) do
    with :error <- IntegratorOptions.for_fit(integration, NIF.integration_defaults()),
         do: {:error, {:invalid_option, :integration}}
  end

  defp whole_integration(_integration, single), do: {:error, {:incompatible_options, [:integration, single]}}

  defp decode_refusal({:ok, _} = ok), do: ok
  defp decode_refusal({:error, _} = error), do: Forces.decode(error)
end

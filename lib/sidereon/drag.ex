defmodule Sidereon.Drag do
  @moduledoc """
  Atmospheric drag parameters, acceleration, and decay estimates.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.Astro.Relative.State
  alias Sidereon.CoreDefaults
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Propagator.PropagationContext
  alias Sidereon.SpaceWeather, as: SpaceWeatherTable
  alias Sidereon.Validation.{Numbers, Options, Terms}

  defmodule SpaceWeather do
    @moduledoc """
    Space-weather inputs for the core drag model.
    """
    @enforce_keys [:f107, :f107a, :ap]
    defstruct [:f107, :f107a, :ap]
    @type t :: %__MODULE__{f107: float(), f107a: float(), ap: float()}
  end

  defmodule Parameters do
    @moduledoc """
    Ballistic drag settings passed to propagation and drag-force calculations.
    """
    @enforce_keys [:bc_factor_m2_kg, :space_weather, :cutoff_altitude_km]
    defstruct [:bc_factor_m2_kg, :space_weather, :cutoff_altitude_km]

    @type t :: %__MODULE__{
            bc_factor_m2_kg: float(),
            space_weather: SpaceWeather.t(),
            cutoff_altitude_km: float()
          }
  end

  defmodule DecayEstimate do
    @moduledoc """
    Estimated decay time and reentry state.
    """
    @enforce_keys [:time_to_decay_s, :reentry_state, :reentry_altitude_km]
    defstruct [:time_to_decay_s, :reentry_state, :reentry_altitude_km]

    @type t :: %__MODULE__{
            time_to_decay_s: float(),
            reentry_state: State.t(),
            reentry_altitude_km: float()
          }
  end

  @spec default_space_weather() :: SpaceWeather.t()
  def default_space_weather do
    fields = NIF.drag_space_weather_default()
    %SpaceWeather{f107: fields.f107, f107a: fields.f107a, ap: fields.ap}
  end

  @spec from_area_mass(number(), number(), number(), keyword()) ::
          {:ok, Parameters.t()} | {:error, atom() | Sidereon.argument_error()}
  @option_keys [:cutoff_altitude_km, :space_weather]
  def from_area_mass(cd, area_m2, mass_kg, opts \\ []) do
    call_params(:drag_parameters_from_area_mass, [
      cd / 1.0,
      area_m2 / 1.0,
      mass_kg / 1.0,
      space_weather_map(Keyword.get(opts, :space_weather, default_space_weather())),
      Keyword.get(opts, :cutoff_altitude_km, CoreDefaults.get(:decay, :reentry_altitude_km)) / 1.0
    ])
  end

  @spec from_bc_factor(number(), keyword()) :: {:ok, Parameters.t()} | {:error, atom() | Sidereon.argument_error()}
  @option_keys [:cutoff_altitude_km, :space_weather]
  def from_bc_factor(bc_factor_m2_kg, opts \\ []) do
    call_params(:drag_parameters_from_bc_factor, [
      bc_factor_m2_kg / 1.0,
      space_weather_map(Keyword.get(opts, :space_weather, default_space_weather())),
      Keyword.get(opts, :cutoff_altitude_km, CoreDefaults.get(:decay, :reentry_altitude_km)) / 1.0
    ])
  end

  @spec from_ballistic_coefficient(number(), keyword()) ::
          {:ok, Parameters.t()} | {:error, atom() | Sidereon.argument_error()}
  @option_keys [:cutoff_altitude_km, :space_weather]
  def from_ballistic_coefficient(bc_kg_m2, opts \\ []) do
    call_params(:drag_parameters_from_ballistic_coefficient, [
      bc_kg_m2 / 1.0,
      space_weather_map(Keyword.get(opts, :space_weather, default_space_weather())),
      Keyword.get(opts, :cutoff_altitude_km, CoreDefaults.get(:decay, :reentry_altitude_km)) / 1.0
    ])
  end

  @spec acceleration(Parameters.t(), State.t()) ::
          {:ok, {float(), float(), float()}} | {:error, atom() | Sidereon.argument_error()}
  def acceleration(%Parameters{} = params, %State{} = state) do
    NIF.drag_force_acceleration(params_map(params), Map.from_struct(state))
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :drag_force_acceleration)
  end

  @doc """
  Estimate the time until the state decays to the reentry altitude.

  Options: `:force_model` (`:j2`, two-body gravity with J2, or `:twobody`; default `:j2`), `:mu_km3_s2`
  (optional gravitational parameter override in km³/s²),
  `:integrator` (`:dp54` or `:rk4`, which run directly when stated), `:method`
  (`:automatic`, `:runge_kutta_4`, `:dormand_prince_54`, `:dormand_prince_853`,
  or `:default` to use `:integrator` directly; a stated `:method` takes
  precedence over `:integrator`, and with neither option the method is
  `:automatic`), `:abs_tol` (default `1.0e-9`),
  `:rel_tol` (default `1.0e-12`), `:min_step` (default `1.0e-6`),
  `:max_step` (default `3600.0`), `:initial_step` (default `60.0`),
  `:max_steps` (default `1_000_000`), `:dense_output` (default `false`),
  `:reentry_altitude_km`, `:scan_step_s`, `:crossing_tolerance_s`,
  `:max_duration_s`, `:max_scan_samples`, `:space_weather_table` (a
  `Sidereon.SpaceWeather` table the drag inputs are read from along the arc)
  and `:space_weather_policy` (a `Sidereon.SpaceWeather.Policy` or keyword list
  the table is read under; without it the table is read under the default
  policy, which refuses Ap values the file does not state and rows with no
  flux observation).

  The method that runs refuses a control that it does not read where it differs
  from the default, as `Sidereon.Propagator.IntegratorOptions` lists them. That, and
  any other value the integration cannot take, returns
  `{:error, {:invalid_input, reason}}`.
  """
  @spec estimate_decay(State.t(), Parameters.t(), keyword()) :: {:ok, DecayEstimate.t()} | {:error, term()}
  def estimate_decay(%State{} = state, %Parameters{} = params, opts \\ []) do
    with {:ok, options} <- decay_options_map(opts, :direct),
         {:ok, weather} <- decay_direct_weather(opts) do
      state_map = Map.from_struct(state)
      params_term = params_map(params)

      result =
        case weather do
          {handle, policy} ->
            NIF.drag_estimate_decay_with_space_weather_table(state_map, params_term, options, handle, policy)

          nil ->
            NIF.drag_estimate_decay(state_map, params_term, options)
        end

      case result do
        {:ok, fields} -> {:ok, to_decay(fields)}
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :drag_estimate_decay)
  end

  def from_area_mass!(cd, area_m2, mass_kg, opts \\ []), do: bang(from_area_mass(cd, area_m2, mass_kg, opts))
  def from_bc_factor!(bc_factor_m2_kg, opts \\ []), do: bang(from_bc_factor(bc_factor_m2_kg, opts))
  def from_ballistic_coefficient!(bc_kg_m2, opts \\ []), do: bang(from_ballistic_coefficient(bc_kg_m2, opts))
  def acceleration!(params, state), do: bang(acceleration(params, state))
  def estimate_decay!(state, params, opts \\ []), do: bang(estimate_decay(state, params, opts))

  defp call_params(fun, args) do
    case apply(NIF, fun, args) do
      {:ok, fields} -> {:ok, to_params(fields)}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, fun)
  end

  @allowed_force_models [:twobody, :j2]
  @allowed_integrators [:dp54, :rk4]
  @allowed_methods [:automatic, :runge_kutta_4, :dormand_prince_54, :dormand_prince_853]
  @decay_common_options [
    :force_model,
    :mu_km3_s2,
    :integrator,
    :method,
    :abs_tol,
    :rel_tol,
    :min_step,
    :max_step,
    :initial_step,
    :max_steps,
    :dense_output,
    :reentry_altitude_km,
    :scan_step_s,
    :crossing_tolerance_s,
    :max_duration_s,
    :max_scan_samples
  ]
  @space_weather_policy_keys [
    :allow_interpolated,
    :allow_not_observed,
    :allow_daily_predicted,
    :allow_monthly_predicted,
    :require_geomagnetic
  ]

  defp decay_options_map(opts, mode) do
    {allowed, unsupported} =
      case mode do
        :direct -> {@decay_common_options ++ [:space_weather_table, :space_weather_policy], []}
        :context -> {@decay_common_options, [:space_weather_table, :space_weather_policy]}
        :source_and_context -> {@decay_common_options ++ [:space_weather_policy], [:space_weather_table]}
      end

    with {:ok, opts} <-
           Options.validate(opts,
             allowed: allowed,
             unsupported: unsupported,
             on_error: fn
               {:unsupported, key} -> {:invalid_option, key}
               {:unknown, key} -> {:invalid_option, key}
               _ -> {:invalid_option, :opts}
             end
           ),
         integration = NIF.integration_defaults(),
         {:ok, force_model} <-
           decay_force_model(Keyword.get(opts, :force_model, CoreDefaults.get(:decay, :force_model)), mode),
         {:ok, mu_km3_s2} <- optional_finite_float(Keyword.get(opts, :mu_km3_s2), :mu_km3_s2),
         {:ok, integrator} <-
           Terms.member(Keyword.get(opts, :integrator, :dp54), @allowed_integrators, fn _ ->
             {:invalid_option, :integrator}
           end),
         {:ok, method} <- decay_method(opts),
         {:ok, abs_tol} <- opt_finite_float(opts, :abs_tol, integration.abs_tol),
         {:ok, rel_tol} <- opt_finite_float(opts, :rel_tol, integration.rel_tol),
         {:ok, min_step} <- opt_finite_float(opts, :min_step, integration.min_step),
         {:ok, max_step} <- opt_finite_float(opts, :max_step, integration.max_step),
         {:ok, initial_step} <- opt_finite_float(opts, :initial_step, integration.initial_step),
         {:ok, max_steps} <- opt_u32(opts, :max_steps, integration.max_steps),
         {:ok, dense_output} <-
           Terms.boolean(Keyword.get(opts, :dense_output, false), fn _ -> {:invalid_option, :dense_output} end),
         {:ok, reentry_altitude_km} <-
           opt_finite_float(opts, :reentry_altitude_km, CoreDefaults.get(:decay, :reentry_altitude_km)),
         {:ok, scan_step_s} <- opt_finite_float(opts, :scan_step_s, CoreDefaults.get(:decay, :scan_step_s)),
         {:ok, crossing_tolerance_s} <-
           opt_finite_float(opts, :crossing_tolerance_s, CoreDefaults.get(:decay, :crossing_tolerance_s)),
         {:ok, max_duration_s} <- opt_finite_float(opts, :max_duration_s, CoreDefaults.get(:decay, :max_duration_s)),
         {:ok, max_scan_samples} <- opt_u32(opts, :max_scan_samples, CoreDefaults.get(:decay, :max_scan_samples)) do
      {:ok,
       %{
         force_model: force_model,
         mu_km3_s2: mu_km3_s2,
         integrator: integrator,
         method: method,
         abs_tol: abs_tol,
         rel_tol: rel_tol,
         min_step: min_step,
         max_step: max_step,
         initial_step: initial_step,
         max_steps: max_steps,
         dense_output: dense_output,
         reentry_altitude_km: reentry_altitude_km,
         scan_step_s: scan_step_s,
         crossing_tolerance_s: crossing_tolerance_s,
         max_duration_s: max_duration_s,
         max_scan_samples: max_scan_samples
       }}
    end
  end

  defp decay_direct_weather(opts) do
    case {Keyword.get(opts, :space_weather_table), Keyword.has_key?(opts, :space_weather_policy),
          Keyword.get(opts, :space_weather_policy)} do
      {%SpaceWeatherTable{handle: handle}, _has_policy?, policy} ->
        with {:ok, native_policy} <- validate_space_weather_policy(policy) do
          {:ok, {handle, native_policy}}
        end

      {nil, true, policy} when not is_nil(policy) ->
        {:error, {:invalid_option, :space_weather_policy}}

      {nil, _has_policy?, _policy} ->
        {:ok, nil}

      {_bad_table, _has_policy?, _policy} ->
        {:error, {:invalid_option, :space_weather_table}}
    end
  end

  defp validate_space_weather_policy(nil), do: {:ok, nil}

  defp validate_space_weather_policy(%SpaceWeatherTable.Policy{} = policy) do
    map = Map.from_struct(policy)

    if Enum.all?(@space_weather_policy_keys, &is_boolean(Map.get(map, &1))) do
      {:ok, SpaceWeatherTable.policy_to_native(policy)}
    else
      {:error, {:invalid_option, :space_weather_policy}}
    end
  end

  defp validate_space_weather_policy(opts) when is_list(opts) do
    with {:ok, opts} <-
           Options.validate(opts,
             allowed: @space_weather_policy_keys,
             on_error: fn _ -> {:invalid_option, :space_weather_policy} end
           ),
         true <- Enum.all?(opts, fn {_k, v} -> is_boolean(v) end) || {:error, {:invalid_option, :space_weather_policy}} do
      {:ok, SpaceWeatherTable.policy_to_native(opts)}
    end
  end

  defp validate_space_weather_policy(_other), do: {:error, {:invalid_option, :space_weather_policy}}

  defp decay_force_model(atom, _mode) when atom in @allowed_force_models, do: {:ok, Atom.to_string(atom)}
  defp decay_force_model(_other, :direct), do: {:error, {:invalid_option, :force_model}}
  defp decay_force_model(atom, _context_mode) when is_atom(atom), do: {:error, "unknown force model"}
  defp decay_force_model(_other, _context_mode), do: {:error, {:invalid_option, :force_model}}

  # Without a stated method, a stated integrator is the method that runs.
  defp decay_method(opts) do
    case Keyword.fetch(opts, :method) do
      :error -> {:ok, if(opts[:integrator] == nil, do: :automatic)}
      {:ok, nil} -> {:ok, nil}
      {:ok, :default} -> {:ok, nil}
      {:ok, method} when method in @allowed_methods -> {:ok, method}
      {:ok, _other} -> {:error, {:invalid_option, :method}}
    end
  end

  defp optional_finite_float(nil, _key), do: {:ok, nil}
  defp optional_finite_float(value, key), do: Numbers.finite_float(value, on_error: fn _ -> {:invalid_option, key} end)

  defp opt_finite_float(opts, key, default) do
    Numbers.finite_float(Keyword.get(opts, key, default), on_error: fn _ -> {:invalid_option, key} end)
  end

  defp opt_u32(opts, key, default) do
    case Keyword.get(opts, key, default) do
      v when is_integer(v) and v >= 0 and v <= 4_294_967_295 -> {:ok, v}
      _other -> {:error, {:invalid_option, key}}
    end
  end

  defp to_params(fields) do
    %Parameters{
      bc_factor_m2_kg: fields.bc_factor_m2_kg,
      space_weather: %SpaceWeather{f107: fields.f107, f107a: fields.f107a, ap: fields.ap},
      cutoff_altitude_km: fields.cutoff_altitude_km
    }
  end

  defp to_decay(fields) do
    state = fields.reentry_state

    %DecayEstimate{
      time_to_decay_s: fields.time_to_decay_s,
      reentry_altitude_km: fields.reentry_altitude_km,
      reentry_state: %State{
        epoch_tdb_seconds: state.epoch_tdb_seconds,
        position_km: state.position_km,
        velocity_km_s: state.velocity_km_s
      }
    }
  end

  defp params_map(%Parameters{} = params) do
    %{
      bc_factor_m2_kg: params.bc_factor_m2_kg,
      f107: params.space_weather.f107,
      f107a: params.space_weather.f107a,
      ap: params.space_weather.ap,
      cutoff_altitude_km: params.cutoff_altitude_km
    }
  end

  defp space_weather_map(%SpaceWeather{} = sw), do: Map.from_struct(sw)
  defp bang({:ok, value}), do: value
  defp bang({:error, reason}), do: raise(ArgumentError, "drag calculation failed: #{inspect(reason)}")

  defmodule DecayError do
    @moduledoc "An orbit decay estimate refusal with its details."
    defstruct [:kind, :detail, :message]
    @type t :: %__MODULE__{kind: atom(), detail: map(), message: String.t()}

    defimpl String.Chars do
      def to_string(error), do: error.message
    end
  end

  @doc """
  Estimate the time to reentry with a shared propagation context and fixed space weather.
  Accepts the integration and scan options of estimate_decay/3.
  """
  @spec estimate_decay_with_context(State.t(), Parameters.t(), PropagationContext.t(), keyword()) ::
          {:ok, DecayEstimate.t()} | {:error, DecayError.t()}
  def estimate_decay_with_context(
        %State{} = state,
        %Parameters{} = parameters,
        %PropagationContext{} = context,
        opts \\ []
      ) do
    decay_with_context(state, parameters, context, nil, opts, :context)
  end

  @doc """
  Estimate the time to reentry with a space-weather table and shared propagation context.
  The table supplies space weather along the arc. Set :space_weather_policy to select its read policy.
  """
  @spec estimate_decay_with_source_and_context(
          State.t(),
          Parameters.t(),
          SpaceWeatherTable.t(),
          PropagationContext.t(),
          keyword()
        ) ::
          {:ok, DecayEstimate.t()} | {:error, DecayError.t()}
  def estimate_decay_with_source_and_context(
        %State{} = state,
        %Parameters{} = parameters,
        %SpaceWeatherTable{handle: table},
        %PropagationContext{} = context,
        opts \\ []
      ) do
    decay_with_context(state, parameters, context, table, opts, :source_and_context)
  end

  defp decay_with_context(state, parameters, context, table, opts, mode) do
    with {:ok, options} <- decay_options_map(opts, mode),
         {:ok, weather} <- decay_context_weather(table, opts) do
      case NIF.drag_estimate_decay_with_context(
             Map.from_struct(state),
             params_map(parameters),
             options,
             context.handle,
             weather
           ) do
        {:ok, fields} -> {:ok, to_decay(fields)}
        {:error, _} = error -> NifCall.decode(error, DecayError)
      end
    else
      {:error, _} = error ->
        NifCall.decode(error, DecayError)
    end
  rescue
    e in ErlangError ->
      NifCall.error(e, __STACKTRACE__, :drag_estimate_decay_with_context) |> NifCall.decode(DecayError)
  end

  defp decay_context_weather(nil, _opts), do: {:ok, nil}

  defp decay_context_weather(table, opts) do
    with {:ok, policy} <- validate_space_weather_policy(Keyword.get(opts, :space_weather_policy)) do
      {:ok, %{table: table, policy: policy}}
    end
  end
end

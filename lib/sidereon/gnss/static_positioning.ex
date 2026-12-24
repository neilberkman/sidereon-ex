defmodule Sidereon.GNSS.StaticPositioning do
  @moduledoc """
  Multi-epoch static GNSS single-point positioning.

  A static solve estimates one shared receiver ECEF position from several
  pseudorange epochs while fitting epoch-local receiver clocks. It is useful
  when a receiver is known to be stationary and the caller wants the stacked
  solution covariance, residuals, and leave-one-out influence diagnostics from
  the core solver.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.Constants
  alias Sidereon.CoreDefaults
  alias Sidereon.GeometryQuality
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.Time
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.OptionKeys

  defmodule Solution do
    @moduledoc """
    Multi-epoch static receiver solution.

    `position` is the shared ITRF/IGS ECEF receiver position in metres.
    `per_epoch_clock` contains the fitted receiver clock for each epoch and
    constellation. `covariance` contains the full stacked state covariance plus
    ECEF and ENU position covariance blocks. Influence and residual fields are
    index-aligned to the input epochs and used measurements. `extrapolated_sats`
    lists, per epoch, the used satellites whose orbit or clock was extrapolated past
    the records of the SP3 product. `rejected_sats`
    lists, per epoch, each satellite left out with its
    `t:Sidereon.GNSS.Positioning.Solution.rejection_reason/0`; with the
    ionosphere requested, a satellite with no resolvable carrier (a GLONASS
    satellite with no channel or a channel outside `-7..6`) is reported as
    `:ionosphere_carrier_unresolved` and the rest of its epoch is solved.
    """

    alias Sidereon.GNSS.Positioning.Solution

    @enforce_keys [
      :position,
      :geodetic,
      :per_epoch_clock,
      :covariance,
      :per_epoch_influence,
      :per_satellite_influence,
      :per_satellite_batch_influence,
      :geometry_quality,
      :residuals_m,
      :used_sats,
      :rejected_sats,
      :metadata,
      :residual_rms_m
    ]
    defstruct [
      :position,
      :geodetic,
      :per_epoch_clock,
      :covariance,
      :per_epoch_influence,
      :per_satellite_influence,
      :per_satellite_batch_influence,
      :geometry_quality,
      :residuals_m,
      :used_sats,
      :rejected_sats,
      :metadata,
      :residual_rms_m,
      extrapolated_sats: []
    ]

    @typedoc "ECEF receiver position in metres."
    @type position :: %{x_m: float(), y_m: float(), z_m: float()}

    @typedoc "Geodetic receiver position in radians and metres."
    @type geodetic :: %{lat_rad: float(), lon_rad: float(), height_m: float()}

    @typedoc "Epoch-local receiver clock estimate for one GNSS system."
    @type clock_bias :: %{epoch_index: non_neg_integer(), system: String.t(), clock_s: float()}

    @typedoc "Static solve covariance blocks."
    @type covariance :: %{
            state_m2: [[float()]],
            position_ecef_m2: [[float()]],
            position_enu_m2: [[float()]]
          }

    @typedoc "Core static solve iteration and model metadata."
    @type metadata :: %{
            iterations: non_neg_integer(),
            converged: boolean(),
            status: Solution.status(),
            outer_iterations: non_neg_integer(),
            final_robust_scale_m: float() | nil,
            used_measurements: non_neg_integer(),
            n_parameters: non_neg_integer(),
            redundancy: integer(),
            ut1_degraded: nil | :before_coverage | :after_coverage
          }

    @typedoc "Decoded multi-epoch static positioning solution."
    @type t :: %__MODULE__{
            position: position(),
            geodetic: geodetic() | nil,
            per_epoch_clock: [clock_bias()],
            covariance: covariance(),
            per_epoch_influence: [map()],
            per_satellite_influence: [map()],
            per_satellite_batch_influence: [map()],
            geometry_quality: GeometryQuality.t(),
            residuals_m: [map()],
            used_sats: [[String.t()]],
            extrapolated_sats: [[String.t()]],
            rejected_sats: [[{String.t(), Solution.rejection_reason()}]],
            metadata: metadata(),
            residual_rms_m: float()
          }
  end

  @typedoc "One static epoch request."
  @type epoch_request ::
          %{
            required(:observations) => [Positioning.observation()],
            required(:epoch) => Positioning.epoch(),
            optional(:weights) => [number()],
            optional(:clock_initial_m) => number(),
            optional(:opts) => keyword()
          }
          | {[Positioning.observation()], Positioning.epoch()}
          | {[Positioning.observation()], Positioning.epoch(), keyword()}

  @typedoc """
  A refusal of a static solve: an option or an epoch that the call does not
  accept, or a core refusal with its owned fields and nested cause.
  """
  @type static_solve_error ::
          {:invalid_option, atom()}
          | {:unsupported_option, atom()}
          | :invalid_epoch
          | Time.epoch_error()
          | Sidereon.argument_error()
          | :empty_epochs
          | {:missing_galileo_nequick_coefficients, non_neg_integer()}
          | {:invalid_input, String.t(), String.t()}
          | {:epoch_input, non_neg_integer(), nested_spp_error()}
          | {:duplicate_observation, non_neg_integer(), String.t()}
          | {:too_few_measurements, non_neg_integer(), non_neg_integer()}
          | {:ephemeris_lost, non_neg_integer(), String.t()}
          | {:singular_geometry, least_squares_error()}
          | {:selection_unsettled, non_neg_integer()}
          | {:ut1_outside_coverage, :before_coverage | :after_coverage}

  @typedoc "A nested single-point positioning failure retained by static solving."
  @type nested_spp_error ::
          {:invalid_input, String.t(), String.t()}
          | {:too_few_satellites, non_neg_integer(), non_neg_integer()}
          | {:singular_geometry, least_squares_error()}
          | {:duplicate_observation, String.t()}
          | {:ephemeris_lost, String.t()}
          | {:selection_unsettled, non_neg_integer()}
          | {:ut1_outside_coverage, :before_coverage | :after_coverage}

  @typedoc "A nested least-squares failure."
  @type least_squares_error ::
          :singular_jacobian
          | {:invalid_input, String.t(), String.t()}

  @solve_wide_options [
    :initial_position,
    :subproblem,
    :with_geodetic,
    :qzss_clock,
    :troposphere_model,
    :huber,
    :huber_k,
    :huber_sigma,
    :huber_max_iter,
    :huber_outer_tol_m,
    :max_pdop,
    :max_gdop,
    :min_plausible_radius_m,
    :max_plausible_radius_m,
    :max_converged_residual_rms_m,
    :coarse_search,
    # The epochs share one source, which has the arithmetic.
    :nequick_g_arithmetic
  ]
  @solve_option_keys [
                       :beidou_klobuchar,
                       :clock_initial_m,
                       :galileo_ionosphere,
                       :galileo_nequick,
                       :glonass_channels,
                       :huber,
                       :huber_k,
                       :huber_max_iter,
                       :huber_outer_tol_m,
                       :huber_sigma,
                       :initial_position,
                       :ionosphere,
                       :klobuchar_alpha,
                       :klobuchar_beta,
                       :nequick_g_arithmetic,
                       :pressure_hpa,
                       :pseudorange_code,
                       :qzss_clock,
                       :relative_humidity,
                       :sbas_iono_grid,
                       :subproblem,
                       :temperature_k,
                       :troposphere,
                       :troposphere_model,
                       :weights,
                       :with_geodetic
                     ] ++ Positioning.solve_policy_options()
  @default_initial_position {0.0, 0.0, 0.0}
  @default_alpha {0.0, 0.0, 0.0, 0.0}
  @default_beta {0.0, 0.0, 0.0, 0.0}

  @doc """
  Solve one static receiver position from multiple pseudorange epochs.

  `source` is a parsed SP3 precise product or broadcast navigation product.
  Each epoch supplies pseudorange observations and a receive epoch. Epoch options
  may override the solve-wide atmosphere, weights, clock seed, and GLONASS
  channel options for that epoch.

  Options:

    * `:initial_position` - shared `{x_m, y_m, z_m}` position seed, default
      `{0.0, 0.0, 0.0}`.
    * `:with_geodetic` - include geodetic output, default `true`.
    * `:ionosphere`, `:galileo_ionosphere`, `:troposphere`, `:klobuchar_alpha`, `:klobuchar_beta`,
      `:pressure_hpa`, `:temperature_k`, `:relative_humidity`,
      `:glonass_channels`, `:pseudorange_code`, `:qzss_clock` (`:gps` or
      `:separate`) and `:troposphere_model` (`:rtklib` or
      `:saastamoinen_niell`) match
      `Sidereon.GNSS.Positioning.solve/4`.
    * `:huber` plus `:huber_k`, `:huber_sigma`, `:huber_max_iter`, and
      `:huber_outer_tol_m` enables the core static Huber reweighting.
    * `:subproblem` - the trust-region step, `:minpack_lmpar` (default) or `:scipy`.
      The minimum is the same, the last digits differ.
    * `:beidou_klobuchar`, `:galileo_nequick`, and `:sbas_iono_grid` supply
      per-epoch ionosphere models on SP3 solves.
    * `:nequick_g_arithmetic` - `:exact` (default) or `:fast` as in
      `Sidereon.GNSS.Positioning.solve/4`, for all epochs.
      A solve of several epochs evaluates tens of thousands of rays, so `:fast`
      saves the most time here.

  The position seed, the output choice, `:subproblem`, `:qzss_clock`, `:troposphere_model`,
  `:nequick_g_arithmetic` and the Huber options hold for all epochs. A solve that
  does not state one takes it from the epochs that do. Epochs that differ from each
  other or from the solve return `{:error, {:unsupported_option, key}}`. The model
  or the arithmetic of a correction that an epoch does not apply does not count. The
  same holds for `:max_pdop`, `:max_gdop`, `:min_plausible_radius_m`,
  `:max_plausible_radius_m`, `:max_converged_residual_rms_m` and `:coarse_search`,
  which limit the one solution of all epochs as in
  `Sidereon.GNSS.Positioning.solve/4`: the PDOP is that of the shared position, the
  RMS that of the residuals of all epochs. A refused solution is
  `{:error, {:singular_geometry, cause}}`, whose cause names the limit. The fault exclusion of
  `:robust` returns `{:error, {:unsupported_option, :robust}}` anywhere.

  Returns `{:ok, %Solution{}}` or `{:error, reason}` with typed static solve
  errors from the core, among them
  `{:ut1_outside_coverage, :before_coverage | :after_coverage}` when the
  ephemeris source refuses a satellite state that reads UT1 outside the UT1
  table, and `{:selection_unsettled, passes}` when the satellite selection,
  re-made at every iterate as RTKLIB `estpos` makes it, did not settle within
  `passes` passes. `metadata.ut1_degraded` names the side of the table a state
  was read outside under a permissive UT1 policy, or is `nil`. A converged
  solve reports `metadata.status` `:selection_settled`.
  """
  @spec solve(SP3.t() | Broadcast.t(), [epoch_request()], keyword()) ::
          {:ok, Solution.t()} | {:error, static_solve_error()}
  @option_keys {@solve_option_keys, epochs: 1}
  def solve(source, epochs, opts \\ [])

  def solve(%SP3{handle: handle}, epochs, opts) when is_list(epochs) do
    run_solve(:sp3, handle, epochs, opts)
  end

  def solve(%Broadcast{handle: handle}, epochs, opts) when is_list(epochs) do
    run_solve(:broadcast, handle, epochs, opts)
  end

  defp run_solve(source, handle, epochs, opts) do
    with :ok <- Positioning.refuse_stated(opts, [:robust]),
         {:ok, opts} <- solve_settings(opts, epochs_options(epochs)),
         {:ok, _} <- Positioning.extra_iono_options_for_source(source, opts),
         # The model holds for the epochs that switch the troposphere on themselves too.
         {:ok, troposphere_model} <- Positioning.troposphere_model_option(opts),
         {:ok, qzss_clock, _model} <-
           Positioning.model_options(Positioning.common_options(opts, epochs_options(epochs))),
         {:ok, normalized_epochs} <- build_epochs(source, epochs, opts),
         {:ok, initial_position} <- initial_position(Keyword.get(opts, :initial_position, @default_initial_position)),
         {:ok, limits, coarse_search_seeds} <- Positioning.solve_policy(opts),
         {:ok, subproblem} <- CoreDefaults.subproblem(opts),
         {:ok, robust} <- robust_arg(opts) do
      nif =
        case source do
          :sp3 -> :static_positioning_solve_sp3
          :broadcast -> :static_positioning_solve_broadcast
        end

      NIF
      |> apply(nif, [
        handle,
        normalized_epochs,
        initial_position,
        Keyword.get(opts, :with_geodetic, CoreDefaults.get(:positioning, :with_geodetic)),
        robust,
        qzss_clock,
        troposphere_model,
        Positioning.nequick_g_arithmetic(opts),
        limits,
        coarse_search_seeds,
        subproblem
      ])
      |> decode()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :static_positioning_solve)
  end

  defp epochs_options(epochs) do
    epochs
    |> Enum.map(fn
      {_observations, _epoch, opts} -> opts
      %{opts: opts} -> opts
      _epoch -> []
    end)
    |> Enum.filter(&Keyword.keyword?/1)
  end

  defp build_epochs(source, epochs, base_opts) do
    epochs
    |> Enum.reduce_while({:ok, []}, fn epoch, {:ok, acc} ->
      case build_epoch(source, epoch, base_opts) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      {:error, _} = err -> err
    end
  end

  defp build_epoch(source, {observations, epoch}, base_opts),
    do: build_epoch(source, {observations, epoch, []}, base_opts)

  defp build_epoch(source, {observations, epoch, epoch_opts}, base_opts) when is_list(epoch_opts) do
    build_epoch(source, %{observations: observations, epoch: epoch, opts: epoch_opts}, base_opts)
  end

  defp build_epoch(source, %{observations: observations, epoch: epoch} = request, base_opts)
       when is_list(observations) do
    epoch_opts = Map.get(request, :opts, [])
    opts = Positioning.epoch_options(base_opts, epoch_opts)
    weights = Map.get(request, :weights, Keyword.get(opts, :weights))

    with :ok <- Positioning.refuse_stated(epoch_opts, [:robust]),
         :ok <- OptionKeys.check(epoch_opts, @solve_option_keys, false),
         {:ok, extra_iono} <- Positioning.extra_iono_options_for_source(source, opts),
         {:ok, _qzss_clock, _troposphere_model} <- Positioning.model_options(opts),
         {:ok, glonass_channels} <- validate_glonass_channels(Keyword.get(opts, :glonass_channels, %{})),
         {:ok, pseudorange_code} <- Positioning.pseudorange_code_option(opts),
         {:ok, observations} <- Positioning.normalize_observations(observations),
         {:ok, t_rx_j2000_s} <- Time.epoch_to_j2000_seconds_fractional(epoch),
         {:ok, second_of_day} <- Time.second_of_day(epoch),
         {:ok, day_of_year} <- Time.day_of_year(epoch),
         {:ok, weights} <- normalize_weights(weights),
         {:ok, alpha} <- tuple4(Keyword.get(opts, :klobuchar_alpha, @default_alpha), :klobuchar_alpha),
         {:ok, beta} <- tuple4(Keyword.get(opts, :klobuchar_beta, @default_beta), :klobuchar_beta),
         {:ok, pressure_hpa} <-
           number_option(Keyword.get(opts, :pressure_hpa, Constants.surface_met_pressure_hpa()), :pressure_hpa),
         {:ok, temperature_k} <-
           number_option(Keyword.get(opts, :temperature_k, Constants.surface_met_temperature_k()), :temperature_k),
         {:ok, relative_humidity} <-
           number_option(
             Keyword.get(opts, :relative_humidity, Constants.surface_met_relative_humidity()),
             :relative_humidity
           ),
         {:ok, clock_initial_m} <-
           number_option(Map.get(request, :clock_initial_m, Keyword.get(opts, :clock_initial_m, 0.0)), :clock_initial_m) do
      {:ok,
       %{
         observations: observations,
         weights: weights,
         t_rx_j2000_s: t_rx_j2000_s,
         t_rx_second_of_day_s: second_of_day,
         day_of_year: day_of_year,
         clock_initial_m: clock_initial_m,
         apply_iono: Keyword.get(opts, :ionosphere, false),
         nequick: Positioning.broadcast_nequick(opts),
         apply_tropo: Keyword.get(opts, :troposphere, false),
         alpha: alpha,
         beta: beta,
         pressure_hpa: pressure_hpa,
         temperature_k: temperature_k,
         relative_humidity: relative_humidity,
         glonass_channels: glonass_channels,
         pseudorange_code: pseudorange_code,
         extra_iono: extra_iono
       }}
    end
  end

  defp build_epoch(_source, _epoch, _base_opts), do: {:error, :invalid_epoch}

  # The options of the solve with the settings that hold for all its epochs. One
  # that only epochs state is taken from them. All that state it have to agree,
  # with each other and with the solve.
  defp solve_settings(opts, epochs_opts) do
    Enum.reduce_while(@solve_wide_options, {:ok, opts}, fn key, {:ok, opts} ->
      stated = for epoch <- epochs_opts, value <- [epoch_setting(key, epoch, opts)], value != nil, do: value

      case if(opts[key] == nil, do: stated, else: [opts[key] | stated]) do
        [] ->
          {:cont, {:ok, opts}}

        [value | others] ->
          if Enum.all?(others, &(OptionKeys.agrees?(&1, value) or OptionKeys.agrees?(value, &1))),
            do: {:cont, {:ok, Keyword.put(opts, key, value)}},
            else: {:halt, {:error, {:unsupported_option, key}}}
      end
    end)
  end

  # The model of a correction that the epoch does not apply does not count.
  defp epoch_setting(key, epoch, opts) do
    correction = %{troposphere_model: :troposphere, nequick_g_arithmetic: :ionosphere}[key]
    applied? = correction == nil or Keyword.get(epoch, correction, opts[correction]) == true
    if applied?, do: epoch[key]
  end

  defp normalize_weights(unstated) when unstated in [nil, []], do: {:ok, nil}

  defp normalize_weights(weights) when is_list(weights) do
    Numbers.finite_float_list(weights, on_error: fn _ -> {:invalid_option, :weights} end)
  end

  defp normalize_weights(_weights), do: {:error, {:invalid_option, :weights}}

  defp initial_position({x, y, z}) when is_number(x) and is_number(y) and is_number(z),
    do: {:ok, {x / 1.0, y / 1.0, z / 1.0}}

  defp initial_position([x, y, z]) when is_number(x) and is_number(y) and is_number(z),
    do: {:ok, {x / 1.0, y / 1.0, z / 1.0}}

  defp initial_position(_other), do: {:error, {:invalid_option, :initial_position}}

  defp robust_arg(opts) do
    case Keyword.get(opts, :huber, false) do
      false ->
        Positioning.optional_huber_tuple(opts)

      true ->
        with {:ok, k} <- number_option(Keyword.get(opts, :huber_k, CoreDefaults.get(:robust, :huber_k)), :huber_k),
             {:ok, sigma} <-
               number_option(Keyword.get(opts, :huber_sigma, CoreDefaults.get(:robust, :huber_sigma)), :huber_sigma),
             {:ok, max_iter} <-
               positive_integer_option(
                 Keyword.get(opts, :huber_max_iter, CoreDefaults.get(:robust, :huber_max_iter)),
                 :huber_max_iter
               ),
             {:ok, outer_tol_m} <-
               number_option(
                 Keyword.get(opts, :huber_outer_tol_m, CoreDefaults.get(:robust, :huber_outer_tol_m)),
                 :huber_outer_tol_m
               ) do
          {:ok, {k, sigma, max_iter, outer_tol_m}}
        end

      _other ->
        {:error, {:invalid_option, :huber}}
    end
  end

  defp validate_glonass_channels(channels) when is_map(channels) do
    if Enum.all?(channels, fn
         {slot, ch}
         when is_integer(slot) and slot >= 0 and slot <= 255 and is_integer(ch) and ch >= -128 and
                ch <= 127 ->
           true

         _ ->
           false
       end) do
      {:ok, Enum.sort(Map.to_list(channels))}
    else
      {:error, {:invalid_option, :glonass_channels}}
    end
  end

  defp validate_glonass_channels(_other), do: {:error, {:invalid_option, :glonass_channels}}

  defp decode({:ok, body}), do: {:ok, decode_solution(body)}
  defp decode({:error, reason}), do: {:error, reason}
  defp decode(other), do: {:error, other}

  defp decode_solution(
         {position, geodetic, per_epoch_clock, covariance, per_epoch_influence, per_satellite_influence,
          per_satellite_batch_influence, geometry_quality, residuals, used_sats, rejected_sats, metadata,
          residual_rms_m, extrapolated_sats}
       ) do
    %Solution{
      position: position_map(position),
      geodetic: geodetic_map(geodetic),
      per_epoch_clock: Enum.map(per_epoch_clock, &clock_map/1),
      covariance: covariance_map(covariance),
      per_epoch_influence: Enum.map(per_epoch_influence, &epoch_influence_map/1),
      per_satellite_influence: Enum.map(per_satellite_influence, &satellite_influence_map/1),
      per_satellite_batch_influence: Enum.map(per_satellite_batch_influence, &satellite_batch_influence_map/1),
      geometry_quality: GeometryQuality.from_nif(geometry_quality),
      residuals_m: Enum.map(residuals, &residual_map/1),
      used_sats: used_sats,
      extrapolated_sats: extrapolated_sats,
      rejected_sats: rejected_sats,
      metadata: metadata_map(metadata),
      residual_rms_m: residual_rms_m
    }
  end

  defp position_map({x, y, z}), do: %{x_m: x, y_m: y, z_m: z}
  defp geodetic_map(nil), do: nil
  defp geodetic_map({lat, lon, h}), do: %{lat_rad: lat, lon_rad: lon, height_m: h}
  defp clock_map({epoch_index, system, clock_s}), do: %{epoch_index: epoch_index, system: system, clock_s: clock_s}

  defp covariance_map({state_m2, ecef_m2, enu_m2}),
    do: %{state_m2: state_m2, position_ecef_m2: ecef_m2, position_enu_m2: enu_m2}

  defp epoch_influence_map(
         {epoch_index, omitted_measurements, status, delta, delta_norm_m, residual_rms_m, min_robust_weight_ratio}
       ) do
    %{
      epoch_index: epoch_index,
      omitted_measurements: omitted_measurements,
      status: status,
      position_delta_m: delta,
      position_delta_norm_m: delta_norm_m,
      residual_rms_m: residual_rms_m,
      min_robust_weight_ratio: min_robust_weight_ratio
    }
  end

  defp satellite_influence_map(
         {epoch_index, satellite_id, status, delta, delta_norm_m, residual_rms_m, residual_m, base_weight,
          effective_weight, robust_weight_ratio}
       ) do
    %{
      epoch_index: epoch_index,
      satellite_id: satellite_id,
      status: status,
      position_delta_m: delta,
      position_delta_norm_m: delta_norm_m,
      residual_rms_m: residual_rms_m,
      residual_m: residual_m,
      base_weight: base_weight,
      effective_weight: effective_weight,
      robust_weight_ratio: robust_weight_ratio
    }
  end

  defp satellite_batch_influence_map(
         {satellite_id, omitted_measurements, status, delta, delta_norm_m, residual_rms_m, min_robust_weight_ratio}
       ) do
    %{
      satellite_id: satellite_id,
      omitted_measurements: omitted_measurements,
      status: status,
      position_delta_m: delta,
      position_delta_norm_m: delta_norm_m,
      residual_rms_m: residual_rms_m,
      min_robust_weight_ratio: min_robust_weight_ratio
    }
  end

  defp residual_map({epoch_index, satellite_id, residual_m, base_weight, effective_weight, robust_weight_ratio}) do
    %{
      epoch_index: epoch_index,
      satellite_id: satellite_id,
      residual_m: residual_m,
      base_weight: base_weight,
      effective_weight: effective_weight,
      robust_weight_ratio: robust_weight_ratio
    }
  end

  defp metadata_map(
         {iterations, converged, status, outer_iterations, final_robust_scale_m, used_measurements, n_parameters,
          redundancy, ut1_degraded}
       ) do
    %{
      iterations: iterations,
      converged: converged,
      status: status,
      outer_iterations: outer_iterations,
      final_robust_scale_m: final_robust_scale_m,
      used_measurements: used_measurements,
      n_parameters: n_parameters,
      redundancy: redundancy,
      ut1_degraded: ut1_degraded
    }
  end

  defp number_option(value, option), do: Numbers.finite_float(value, on_error: fn _ -> {:invalid_option, option} end)

  defp positive_integer_option(value, _option) when is_integer(value) and value > 0, do: {:ok, value}
  defp positive_integer_option(_value, option), do: {:error, {:invalid_option, option}}

  defp tuple4({a, b, c, d}, option), do: tuple4([a, b, c, d], option)

  defp tuple4([a, b, c, d], _option) when is_number(a) and is_number(b) and is_number(c) and is_number(d),
    do: {:ok, {a / 1.0, b / 1.0, c / 1.0, d / 1.0}}

  defp tuple4(_value, option), do: {:error, {:invalid_option, option}}
end

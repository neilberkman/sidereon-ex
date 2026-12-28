defmodule Sidereon.GNSS.SPP do
  @moduledoc """
  RINEX observation convenience entry points for GNSS single-point positioning.

  This module assembles the epochs of an observation file over any ephemeris
  source. Each usable observation epoch becomes the same SPP inputs
  consumed by `Sidereon.GNSS.Positioning`, and can serially solve every assembled
  epoch in one native call.

  The coefficients of the ionosphere and the GLONASS channels are those of the navigation
  product of the source, also of one with SSR or SBAS corrections. The ionosphere grid of the
  GEO of a `Sidereon.GNSS.SBAS.CorrectedEphemeris` goes before the coefficients, unless
  `:galileo_ionosphere` states a model.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.Ionosphere.Numeric
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.Positioning.Decode
  alias Sidereon.GNSS.Positioning.Inputs
  alias Sidereon.GNSS.Positioning.Solution
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.RTCM
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.NifCallback
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.OptionKeys

  require NifCallback

  @spp_inputs_from_rinex_obs_keys [
    :codes,
    :galileo_ionosphere,
    :huber,
    :huber_k,
    :huber_max_iter,
    :huber_outer_tol_m,
    :huber_sigma,
    :initial_guess,
    :ionosphere,
    :nequick_g_arithmetic,
    :pressure_hpa,
    :qzss_clock,
    :relative_humidity,
    :robust,
    :satellites,
    :temperature_k,
    :troposphere,
    :troposphere_model
  ]

  defmodule RinexSppSource do
    @moduledoc """
    Ephemeris source that adds a broadcast navigation product to another source.
    It serves every solve that takes an ephemeris source. Its `ephemeris` cannot be
    another `RinexSppSource`, nor a `Sidereon.GNSS.EphemerisSource.WithIonosphere`, which
    goes around this one.

    Matches `sidereon::RinexSppSource`. Use `with_broadcast_context/2` for the
    precise-SP3-plus-RINEX-NAV path, where the precise ephemeris supplies
    satellite states and the broadcast product supplies ionosphere coefficients,
    GLONASS FDMA channels, and broadcast clocks for RTKLIB precise placement.
    """

    @enforce_keys [:ephemeris]
    defstruct [:ephemeris, :broadcast]

    @type t :: %__MODULE__{
            ephemeris: EphemerisSource.t(),
            broadcast: Broadcast.t() | nil
          }

    @doc "Build a delegating RINEX SPP source with no broadcast assembly context."
    @spec new(EphemerisSource.t()) :: t()
    def new(ephemeris), do: %__MODULE__{ephemeris: ephemeris, broadcast: nil}

    @doc "Build a delegating RINEX SPP source paired with broadcast NAV metadata."
    @spec with_broadcast_context(EphemerisSource.t(), Broadcast.t()) :: t()
    def with_broadcast_context(ephemeris, %Broadcast{} = broadcast) do
      %__MODULE__{ephemeris: ephemeris, broadcast: broadcast}
    end

    @doc """
    Evaluate ECEF position in metres and optional clock offset in seconds at
    `t_j2000_s` using the record selected at `selection_j2000_s`.
    """
    @spec try_position_optional_clock_selected_at_j2000_s(t(), String.t(), number(), number()) ::
            {:ok, EphemerisSource.optional_clock_state() | nil} | {:error, term()}
    def try_position_optional_clock_selected_at_j2000_s(%__MODULE__{} = source, sat_id, t_j2000_s, selection_j2000_s) do
      EphemerisSource.try_position_optional_clock_selected_at_j2000_s(
        source,
        sat_id,
        t_j2000_s,
        selection_j2000_s
      )
    end
  end

  defmodule EpochInputs do
    @moduledoc """
    One RINEX or RTCM MSM observation epoch assembled into SPP solve inputs.

    `qzss_clock`, `troposphere_model` and `galileo_ionosphere` record the model selectors applied
    during assembly and solve. `galileo_nequick` holds the broadcast GAL
    coefficients of an epoch with Galileo whose model is not `:gps_klobuchar`. Assembled
    inputs do not carry the arithmetic. State `:nequick_g_arithmetic` again in the
    call that solves them; otherwise the solve is exact.

    The other fields hold what the solve of the epoch reads, in the form that the
    options of `Sidereon.GNSS.Positioning.solve/4` take:

      * `klobuchar` - the GPS coefficients `%{alpha: tuple4, beta: tuple4}`, for
        `:klobuchar_alpha` and `:klobuchar_beta`, or `nil` where the source has none
      * `beidou_klobuchar` - the BeiDou coefficients in the same form, or `nil` where
        BeiDou takes the GPS ones or the epoch has no ionosphere correction
      * `met` - `%{pressure_hpa: _, temperature_k: _, relative_humidity: _}`, or `nil`
        for the standard atmosphere at the height of the receiver
      * `robust` - `nil`, or the tuning `:huber_k`, `:huber_sigma`, `:huber_max_iter` and
        `:huber_outer_tol_m` of a solve with `huber: true`
      * `pseudorange_code` - `:single_frequency` or `:ionosphere_free`
      * `sbas_iono_grid` - a `Sidereon.GNSS.SBAS.IonoGrid`, or `nil`

    An epoch solved again with all of them gives the same bits as
    `Sidereon.GNSS.SPP.solve_spp_from_rinex_obs/3`.
    """

    @enforce_keys [
      :epoch_index,
      :epoch,
      :observations,
      :t_rx_j2000_s,
      :t_rx_second_of_day_s,
      :day_of_year,
      :initial_guess,
      :corrections,
      :glonass_channels,
      :qzss_clock,
      :troposphere_model,
      :klobuchar
    ]
    defstruct [
      :epoch_index,
      :epoch,
      :observations,
      :t_rx_j2000_s,
      :t_rx_second_of_day_s,
      :day_of_year,
      :initial_guess,
      :corrections,
      :glonass_channels,
      :qzss_clock,
      :troposphere_model,
      :klobuchar,
      :beidou_klobuchar,
      :galileo_nequick,
      :met,
      :robust,
      :sbas_iono_grid,
      galileo_ionosphere: :broadcast,
      pseudorange_code: :single_frequency
    ]

    @type tuple4 :: {float(), float(), float(), float()}
    @type klobuchar :: %{alpha: tuple4(), beta: tuple4()}

    @type t :: %__MODULE__{
            epoch_index: non_neg_integer(),
            epoch: tuple(),
            observations: [{String.t(), float()}],
            t_rx_j2000_s: float(),
            t_rx_second_of_day_s: float(),
            day_of_year: float(),
            initial_guess: {float(), float(), float(), float()},
            corrections: %{ionosphere: boolean(), troposphere: boolean()},
            glonass_channels: %{non_neg_integer() => integer()},
            qzss_clock: :gps | :separate,
            troposphere_model: :rtklib | :saastamoinen_niell,
            galileo_nequick: %{ai0: float(), ai1: float(), ai2: float()} | nil,
            galileo_ionosphere: :broadcast | :gps_klobuchar | :nequick_g,
            klobuchar: klobuchar() | nil,
            beidou_klobuchar: klobuchar() | nil,
            met: %{pressure_hpa: float(), temperature_k: float(), relative_humidity: float()} | nil,
            robust:
              %{
                huber_k: float(),
                huber_sigma: float(),
                huber_max_iter: pos_integer(),
                huber_outer_tol_m: float()
              }
              | nil,
            pseudorange_code: :single_frequency | :ionosphere_free,
            sbas_iono_grid: IonoGrid.t() | nil
          }
  end

  defmodule EpochSolution do
    @moduledoc """
    One assembled RINEX observation epoch paired with its SPP solve result.
    """

    @enforce_keys [:epoch_index, :epoch, :solution, :solved?]
    defstruct [:epoch_index, :epoch, :solution, :solved?]

    @type t :: %__MODULE__{
            epoch_index: non_neg_integer(),
            epoch: tuple(),
            solution: {:ok, Solution.t()} | {:error, term()},
            solved?: boolean()
          }
  end

  @typedoc "Options used while assembling RINEX observation epochs into SPP inputs."
  @type rinex_option ::
          {:codes, %{String.t() => [String.t()]} | keyword([String.t()])}
          | {:ionosphere, boolean()}
          | {:galileo_ionosphere, :broadcast | :gps_klobuchar | :nequick_g}
          | {:nequick_g_arithmetic, Positioning.nequick_g_arithmetic()}
          | {:troposphere, boolean()}
          | {:initial_guess, {number(), number(), number(), number()} | [number()]}
          | {:satellites, [String.t()]}
          | {:pressure_hpa, number()}
          | {:temperature_k, number()}
          | {:relative_humidity, number()}
          | {:qzss_clock, :gps | :separate}
          | {:troposphere_model, :rtklib | :saastamoinen_niell}
          | {:huber, boolean()}
          | {:huber_k, number()}
          | {:huber_sigma, number()}
          | {:huber_max_iter, pos_integer()}
          | {:huber_outer_tol_m, number()}

  @typedoc "Solve policy options for `solve_spp_from_rinex_obs/3`."
  @type solve_option ::
          rinex_option()
          | {:with_geodetic, boolean()}
          | {:max_pdop, number()}
          | {:max_gdop, number()}
          | {:min_plausible_radius_m, number()}
          | {:max_plausible_radius_m, number()}
          | {:max_converged_residual_rms_m, number()}
          | {:coarse_search_seeds, pos_integer()}
          | {:coarse_search, boolean() | pos_integer() | [seeds: pos_integer()] | nil}

  @typedoc "Sources accepted by the RINEX SPP assembly and solve helpers."
  @type rinex_spp_source :: EphemerisSource.t()

  @doc """
  Return the time scale of the receive epochs RINEX SPP assembly supplies for `source`,
  or `nil` when assembly keeps the observation file's own scale.

  A `Sidereon.GNSS.Broadcast` source returns `"GPST"`. A precise source returns the
  time scale of its product, and a source that wraps others that of its ephemeris.

  Raises `ArgumentError` when `source` is not an ephemeris source or is misconfigured.
  """
  @spec rinex_spp_receive_time_scale(rinex_spp_source()) :: String.t() | nil
  def rinex_spp_receive_time_scale(source) do
    with {:ok, source_term} <- EphemerisSource.to_nif_term(source),
         scale when is_binary(scale) or is_nil(scale) <- NifCallback.call(NIF.rinex_spp_receive_time_scale(source_term)) do
      scale
    else
      {:error, :invalid_source} -> raise ArgumentError, "expected an ephemeris source"
      {:error, reason} when is_binary(reason) -> raise ArgumentError, reason
      {:error, reason} -> raise ArgumentError, "misconfigured source: #{inspect(reason)}"
    end
  end

  @doc """
  Assemble usable RINEX OBS epochs into SPP inputs over an ephemeris source.

  `source` is any `t:Sidereon.GNSS.EphemerisSource.t/0`, and `obs` is a parsed
  `Sidereon.GNSS.RINEX.Observations` product. The coefficients of the ionosphere
  come from the navigation products of the source. A precise product has none:
  `Sidereon.GNSS.SPP.RinexSppSource.with_broadcast_context/2` adds a navigation
  product to it. The returned list has one element
  per usable non-event RINEX epoch with at least one selected pseudorange.
  An observation receive epoch with no label in GPS time or the ephemeris time
  scale returns `{:error, {:undefined_receive_time, epoch_index, observation_scale, target_scale}}`.

  Options:

    * `:codes` - per-system pseudorange code policy, e.g. `%{"G" => ["C1C"]}`;
      omitted means the core default for the RINEX version. The list of a system is
      an order of preference and takes the place of the default of that system; the
      systems that are not named keep theirs, and `:satellites` selects among them.
      An empty map or list, a repeated code and one that the system does not have
      are refused with `{:error, {:invalid_option, :codes}}`.
    * `:ionosphere` / `:troposphere` - requested corrections, both default `true`.
      Without GPS coefficients in the source a solve with the ionosphere returns
      `{:error, :missing_klobuchar_coefficients}` for its epoch.
    * `:galileo_ionosphere` - `:broadcast` (default), which is NeQuick-G where the
      source has GAL coefficients and the GPS model elsewhere, `:nequick_g` or
      `:gps_klobuchar`. With the ionosphere corrected, `:nequick_g` requires GAL
      coefficients for each epoch with Galileo pseudoranges. Missing data returns
      `{:error, {:missing_galileo_nequick_coefficients, epoch_index}}`.
    * `:nequick_g_arithmetic` - `:exact` (default) or `:fast`, the arithmetic of
      NeQuick-G in `solve_spp_from_rinex_obs/3`, see
      `Sidereon.GNSS.Ionosphere.nequick_g_stec/3`. `:fast` is refused with
      `:gps_klobuchar`. Assembled inputs do not carry the arithmetic. State
      `:nequick_g_arithmetic` again in the call that solves them; otherwise the
      solve is exact. Any other value returns
      `{:error, {:invalid_option, :nequick_g_arithmetic}}`.
    * `:initial_guess` - optional `{x_m, y_m, z_m, b_m}`; omitted uses the RINEX
      `APPROX POSITION XYZ` with zero clock.
    * `:satellites` - optional satellite id allow-list; an empty one is refused.
    * `:pressure_hpa`, `:temperature_k`, `:relative_humidity` - weather at the
      receiver for the troposphere model, as in `Sidereon.GNSS.Positioning.solve/4`.
      Refused with `:rtklib`, which has none.
    * `:qzss_clock` and `:troposphere_model` - clock grouping and troposphere
      implementation selectors, defaulting to `:gps` and `:saastamoinen_niell`.
    * `:huber` plus `:huber_k`, `:huber_sigma`, `:huber_max_iter`, and
      `:huber_outer_tol_m` - optional robust reweighting for each assembled solve.
  """
  @spec spp_inputs_from_rinex_obs(rinex_spp_source(), Observations.t(), [rinex_option()]) ::
          {:ok, [EpochInputs.t()]} | {:error, term()}
  @option_keys @spp_inputs_from_rinex_obs_keys
  def spp_inputs_from_rinex_obs(source, obs, opts \\ [])

  def spp_inputs_from_rinex_obs(source, %Observations{handle: obs}, opts) when is_list(opts) do
    with {:ok, source_term} <- EphemerisSource.to_nif_term(source) do
      call_inputs(source_term, obs, opts)
    end
  end

  def spp_inputs_from_rinex_obs(%Observations{handle: _} = obs, source, opts) when is_list(opts) do
    spp_inputs_from_rinex_obs(source, obs, opts)
  end

  @doc """
  Assemble RINEX OBS epochs and solve each epoch serially with SPP.

  The source and RINEX observation arguments match `spp_inputs_from_rinex_obs/3`.
  Observation-assembly errors retain their core category, for example
  `{:error, {:observation, {:parse, message}}}` or
  `{:error, {:observation, {:invalid_input, message}}}`. Other core errors use
  their core variant name as the nested reason tag, such as
  `{:observation, {:epoch_out_of_range, message}}`.
  Per-epoch solve failures are retained in the returned list as
  `%EpochSolution{solution: {:error, reason}}`.

  Additional solve options:

    * `:with_geodetic` - include geodetic output in successful solutions,
      default `true`.
    * `:max_pdop` - optional positive PDOP ceiling.
    * `:max_gdop` - optional positive GDOP ceiling.
    * `:min_plausible_radius_m` - optional lower geocentric radius bound (m).
    * `:max_plausible_radius_m` - optional upper geocentric radius bound (m).
    * `:max_converged_residual_rms_m` - optional converged residual RMS bound (m).
    * `:coarse_search_seeds` - optional positive cold-start search seed count.
    * `:coarse_search` - the same search in the forms of
      `Sidereon.GNSS.Positioning.solve/4`. Stating both is an error.
  """
  @spec solve_spp_from_rinex_obs(rinex_spp_source(), Observations.t(), [solve_option()]) ::
          {:ok, [EpochSolution.t()]} | {:error, term()}
  @option_keys [
    :coarse_search,
    :coarse_search_seeds,
    :codes,
    :galileo_ionosphere,
    :huber,
    :huber_k,
    :huber_max_iter,
    :huber_outer_tol_m,
    :huber_sigma,
    :initial_guess,
    :ionosphere,
    :max_converged_residual_rms_m,
    :max_gdop,
    :max_pdop,
    :max_plausible_radius_m,
    :min_plausible_radius_m,
    :nequick_g_arithmetic,
    :pressure_hpa,
    :qzss_clock,
    :relative_humidity,
    :robust,
    :satellites,
    :temperature_k,
    :troposphere,
    :troposphere_model,
    :with_geodetic
  ]
  def solve_spp_from_rinex_obs(source, obs, opts \\ [])

  def solve_spp_from_rinex_obs(source, %Observations{handle: obs}, opts) when is_list(opts) do
    with {:ok, source_term} <- EphemerisSource.to_nif_term(source),
         {:ok, validation_tuple} <- Inputs.limits(opts),
         {:ok, coarse_search_seeds} <- coarse_search_seeds(opts),
         {:ok, assembly} <- assembly_options(opts) do
      case NifCallback.call(
             NIF.solve_spp_from_rinex_obs(
               source_term,
               obs,
               assembly,
               Keyword.get(opts, :with_geodetic, CoreDefaults.get(:positioning, :with_geodetic)),
               validation_tuple,
               coarse_search_seeds
             )
           ) do
        {:ok, epochs} -> {:ok, Enum.map(epochs, &decode_epoch_solution/1)}
        {:error, _} = err -> err
        other -> {:error, other}
      end
    end
  rescue
    e in [ErlangError, ArgumentError] ->
      NifCall.pass_on(e, __STACKTRACE__)
      {:error, nif_error_reason(e)}
  end

  def solve_spp_from_rinex_obs(%Observations{handle: _} = obs, source, opts) when is_list(opts) do
    solve_spp_from_rinex_obs(source, obs, opts)
  end

  defp coarse_search_seeds(opts) do
    case {Inputs.coarse_search_count(Keyword.get(opts, :coarse_search)), Keyword.get(opts, :coarse_search_seeds)} do
      {:invalid, _seeds} -> {:error, {:invalid_option, :coarse_search}}
      {nil, seeds} -> optional_positive_integer(seeds, :coarse_search_seeds)
      {count, nil} -> {:ok, count}
      {_count, _seeds} -> {:error, {:incompatible_options, [:coarse_search, :coarse_search_seeds]}}
    end
  end

  defp call_inputs(source, obs, opts) do
    with {:ok, assembly} <- assembly_options(opts) do
      decode_inputs(NifCallback.call(NIF.spp_inputs_from_rinex_obs(source, obs, assembly)), galileo_ionosphere(opts))
    end
  rescue
    e in [ErlangError, ArgumentError] ->
      NifCall.pass_on(e, __STACKTRACE__)
      {:error, nif_error_reason(e)}
  end

  @doc """
  Assemble RTCM MSM field maps over any ephemeris source, with the same options as
  `spp_inputs_from_rinex_obs/3`. The default code policy uses the codes that MSM
  messages carry.
  The initial guess defaults to four zeros.

  For each distinct system letter and raw MSM epoch time, `map_epoch` returns
  `{seconds_since_j2000, {{year, month, day}, {hour, minute, second}}}` or
  `nil` to skip that epoch. The date must exist in the Gregorian calendar
  and the clock must give a time within the day. A UTC leap label is
  accepted when it falls within the last minute's actual length. A skipped
  UTC label is invalid.
  Invalid labels give `{:error, {:invalid_msm_epoch, system, time}}`.
  The result keeps stream order.
  """
  @spec spp_inputs_from_rtcm_msm(
          rinex_spp_source(),
          [map()],
          (String.t(), non_neg_integer() -> {number(), tuple()} | nil),
          [rinex_option()]
        ) ::
          {:ok, [EpochInputs.t()]} | {:error, term()}
  @option_keys @spp_inputs_from_rinex_obs_keys
  def spp_inputs_from_rtcm_msm(source, messages, map_epoch, opts \\ []) do
    with {:ok, source_term} <- EphemerisSource.to_nif_term(source),
         {:ok, assembly} <- assembly_options(opts),
         {:ok, times} <- msm_times(messages, map_epoch) do
      rows = Enum.map(messages, &RTCM.msm_fields/1)

      decode_inputs(
        NifCallback.call(NIF.spp_inputs_from_rtcm_msm(source_term, rows, times, assembly)),
        galileo_ionosphere(opts)
      )
    end
  rescue
    e in [ErlangError, ArgumentError] ->
      NifCall.pass_on(e, __STACKTRACE__)
      {:error, nif_error_reason(e)}
  end

  defp msm_times(messages, map_epoch) do
    messages
    |> Enum.map(&{&1.system, &1.header.epoch_time})
    |> Enum.uniq()
    |> Enum.reduce_while({:ok, []}, fn {system, time}, {:ok, acc} ->
      case msm_time(map_epoch.(system, time)) do
        nil -> {:cont, {:ok, acc}}
        {:ok, seconds, label} -> {:cont, {:ok, [{system, time, seconds, label} | acc]}}
        :invalid -> {:halt, {:error, {:invalid_msm_epoch, system, time}}}
      end
    end)
  end

  defp msm_time(nil), do: nil

  defp msm_time({seconds, {{year, month, day} = date, {h, m, s}}})
       when is_integer(month) and is_integer(day) and h in 0..23 and m in 0..59 and is_number(s) and s >= 0 and s < 61 do
    with true <- Numeric.i32?(year) and Calendar.ISO.valid_date?(year, month, day),
         {:ok, seconds} <- Numeric.float(seconds) do
      {:ok, seconds, {date, {h, m, s / 1.0}}}
    else
      _ -> :invalid
    end
  end

  defp msm_time(_), do: :invalid

  defp decode_inputs({:ok, epochs}, model), do: {:ok, Enum.map(epochs, &decode_epoch_inputs(&1, model))}
  defp decode_inputs({:error, _} = err, _model), do: err
  defp decode_inputs(other, _model), do: {:error, other}

  defp assembly_options(opts) do
    with :ok <- selection(opts, :codes),
         :ok <- selection(opts, :satellites),
         {:ok, codes} <- codes_arg(Keyword.get(opts, :codes)),
         {:ok, initial_guess} <- initial_guess_arg(Keyword.get(opts, :initial_guess)),
         {:ok, models} <- opts |> Keyword.delete(:initial_guess) |> Inputs.models(),
         {:ok, robust} <- robust_arg(opts) do
      {:ok,
       %{
         codes: codes,
         apply_iono: models.ionosphere,
         apply_tropo: models.troposphere,
         initial_guess: initial_guess,
         satellites: Keyword.get(opts, :satellites),
         met: models.met,
         robust: robust,
         qzss_clock: models.qzss_clock,
         troposphere_model: models.troposphere_model,
         galileo_ionosphere: models.galileo,
         nequick_g_arithmetic: models.nequick_g_arithmetic
       }}
    end
  end

  defp galileo_ionosphere(opts), do: Keyword.get(opts, :galileo_ionosphere, :broadcast)

  # A selection that comes out empty is refused, so that it is not taken for all.
  defp selection(opts, key) do
    if Keyword.get(opts, key) in [[], %{}], do: {:error, {:invalid_option, key}}, else: :ok
  end

  defp codes_arg(nil), do: {:ok, nil}

  defp codes_arg(codes) when is_map(codes) or is_list(codes) do
    if Enum.all?(codes, fn entry -> match?({_system, [_ | _]}, entry) or match?({_system, []}, entry) end),
      do:
        {:ok,
         codes
         |> Enum.map(fn {system, selected} -> {to_string(system), Enum.map(selected, &to_string/1)} end)
         |> Enum.sort()},
      else: {:error, {:invalid_option, :codes}}
  end

  defp codes_arg(_other), do: {:error, {:invalid_option, :codes}}

  defp initial_guess_arg(nil), do: {:ok, nil}

  defp initial_guess_arg({a, b, c, d}) do
    Numbers.finite_tuple4({a, b, c, d}, on_error: fn _ -> {:invalid_option, :initial_guess} end)
  end

  defp initial_guess_arg([a, b, c, d]) do
    Numbers.finite_tuple4({a, b, c, d}, on_error: fn _ -> {:invalid_option, :initial_guess} end)
  end

  defp initial_guess_arg(_other), do: {:error, {:invalid_option, :initial_guess}}

  defp robust_arg(opts) do
    robust = Keyword.get(opts, :robust)

    case Keyword.get(opts, :huber, false) do
      true ->
        if is_nil(robust) do
          Inputs.huber_tuple(opts)
        else
          {:error, {:incompatible_options, [:robust, :huber]}}
        end

      false ->
        with :ok <- OptionKeys.idle(opts, CoreDefaults.settings(:robust)),
             do: validate_explicit_robust_tuple(robust)

      _other ->
        {:error, {:invalid_option, :huber}}
    end
  end

  defp validate_explicit_robust_tuple(nil), do: {:ok, nil}

  defp validate_explicit_robust_tuple({k, sigma, max_iter}) do
    case Inputs.huber_tuple(huber_k: k, huber_sigma: sigma, huber_max_iter: max_iter) do
      {:ok, tuple} -> {:ok, tuple}
      {:error, _} -> {:error, {:invalid_option, :robust}}
    end
  end

  defp validate_explicit_robust_tuple({k, sigma, max_iter, outer_tol_m}) do
    case Inputs.huber_tuple(
           huber_k: k,
           huber_sigma: sigma,
           huber_max_iter: max_iter,
           huber_outer_tol_m: outer_tol_m
         ) do
      {:ok, tuple} -> {:ok, tuple}
      {:error, _} -> {:error, {:invalid_option, :robust}}
    end
  end

  defp validate_explicit_robust_tuple(_other), do: {:error, {:invalid_option, :robust}}

  defp optional_positive_integer(nil, _key), do: {:ok, nil}
  defp optional_positive_integer(value, _key) when is_integer(value) and value > 0, do: {:ok, value}
  defp optional_positive_integer(_value, key), do: {:error, {:invalid_option, key}}

  defp decode_epoch_inputs(
         {epoch_index, epoch, observations, t_rx_j2000_s, t_rx_second_of_day_s, day_of_year, initial_guess,
          {ionosphere, troposphere}, glonass_channels, qzss_clock, troposphere_model, galileo, klobuchar,
          beidou_klobuchar, met, robust, pseudorange_code, sbas_iono_grid},
         model
       ) do
    %EpochInputs{
      epoch_index: epoch_index,
      epoch: epoch,
      observations: observations,
      t_rx_j2000_s: t_rx_j2000_s,
      t_rx_second_of_day_s: t_rx_second_of_day_s,
      day_of_year: day_of_year,
      initial_guess: initial_guess,
      corrections: %{ionosphere: ionosphere, troposphere: troposphere},
      glonass_channels: Map.new(glonass_channels),
      qzss_clock: decode_model_name(qzss_clock),
      troposphere_model: decode_model_name(troposphere_model),
      galileo_nequick: decode_galileo(galileo),
      galileo_ionosphere: model,
      klobuchar: decode_klobuchar(klobuchar),
      # A solve without the ionosphere refuses these coefficients.
      beidou_klobuchar: if(ionosphere, do: decode_klobuchar(beidou_klobuchar)),
      met: decode_met(met),
      robust: decode_robust(robust),
      pseudorange_code: pseudorange_code,
      sbas_iono_grid: sbas_iono_grid && %IonoGrid{handle: sbas_iono_grid}
    }
  end

  defp decode_galileo(nil), do: nil
  defp decode_galileo({a, b, c}), do: %{ai0: a, ai1: b, ai2: c}

  defp decode_klobuchar(nil), do: nil
  defp decode_klobuchar({alpha, beta}), do: %{alpha: alpha, beta: beta}

  defp decode_met(nil), do: nil

  defp decode_met({pressure_hpa, temperature_k, relative_humidity}),
    do: %{pressure_hpa: pressure_hpa, temperature_k: temperature_k, relative_humidity: relative_humidity}

  defp decode_robust(nil), do: nil

  defp decode_robust({k, sigma, max_iter, outer_tol_m}),
    do: %{huber_k: k, huber_sigma: sigma, huber_max_iter: max_iter, huber_outer_tol_m: outer_tol_m}

  defp decode_epoch_solution({epoch_index, epoch, solution_term}) do
    solution = Decode.decode(solution_term)
    %EpochSolution{epoch_index: epoch_index, epoch: epoch, solution: solution, solved?: match?({:ok, _}, solution)}
  end

  defp nif_error_reason(error), do: Map.get(error, :original, Exception.message(error))

  defp decode_model_name("gps"), do: :gps
  defp decode_model_name("separate"), do: :separate
  defp decode_model_name("rtklib"), do: :rtklib
  defp decode_model_name("saastamoinen_niell"), do: :saastamoinen_niell
end

defmodule Sidereon.GNSS.Positioning.Inputs do
  @moduledoc false

  # The options of a position solve, and the map in which the NIF gets one epoch. Every
  # solve goes through this module, over every ephemeris source, so that an option means
  # the same in all of them. What only the products behind the source can tell, such as
  # missing coefficients, the NIF reports.

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.Time
  alias Sidereon.GNSS.Time.ExactEpoch
  alias Sidereon.Validation.{Numbers, OptionKeys, Terms}

  @default_initial_guess {0.0, 0.0, 0.0, 0.0}
  # Default number of golden-spiral surface seeds when `:coarse_search` is on
  # without an explicit count. Pinned by the cold-start measurement: this many
  # seeds cover the sphere finely enough that at least one lands in the
  # convergence basin on the ESBC00DNK GPS-L1 arc, with margin under the bar.
  @default_coarse_seeds 24
  @zeros {0.0, 0.0, 0.0, 0.0}

  @surface_met [:pressure_hpa, :temperature_k, :relative_humidity]
  @klobuchar [:klobuchar_alpha, :klobuchar_beta]
  # The other ionosphere models, which a stated grid replaces.
  @coefficients @klobuchar ++ [:beidou_klobuchar, :galileo_nequick, :galileo_ionosphere]
  @policy_options [
    :max_pdop,
    :max_gdop,
    :min_plausible_radius_m,
    :max_plausible_radius_m,
    :max_converged_residual_rms_m,
    :coarse_search,
    :huber,
    :robust
  ]
  @huber_tuning_options [:huber_k, :huber_sigma, :huber_max_iter, :huber_outer_tol_m]
  @ionosphere_options @coefficients ++ [:nequick_g_arithmetic, :sbas_iono_grid, :sbas_iono_variance_model]
  @troposphere_options [:troposphere_model | @surface_met]
  # What describes one epoch. The fallback solve takes these a second time.
  @model_options [
                   :ionosphere,
                   :troposphere,
                   :glonass_channels,
                   :initial_guess,
                   :pseudorange_code,
                   :qzss_clock
                 ] ++ @ionosphere_options ++ @troposphere_options

  @type t :: map()

  @doc "The options of the corrections, the models and the start of a solve."
  @spec model_options() :: [atom()]
  def model_options, do: @model_options

  @doc "The options that limit the solution or change the way it is found."
  @spec policy_options() :: [atom()]
  def policy_options, do: @policy_options

  @spec huber_tuning_options() :: [atom()]
  def huber_tuning_options, do: @huber_tuning_options

  @doc "The options of the ionosphere and the troposphere."
  @spec atmosphere_options() :: [atom()]
  def atmosphere_options, do: @ionosphere_options ++ @troposphere_options

  @doc """
  One epoch for the NIF.

  Settings: `:robust`, the tuning of the reweighting from `optional_huber_tuple/1`;
  `:epoch_index`, the place of the epoch in the call; `:exact_epoch`, the
  `Sidereon.GNSS.Time.ExactEpoch` of reception, whose civil label `epoch` has to be.
  """
  @spec epoch(keyword(), term(), term(), keyword()) :: {:ok, t()} | {:error, term()}
  def epoch(opts, observations, epoch, settings \\ []) do
    with {:ok, models} <- models(opts),
         {:ok, observations} <- normalize_observations(observations),
         {:ok, receive_epoch} <- exact_epoch(settings[:exact_epoch], epoch),
         {:ok, t_rx_j2000_s} <- Time.epoch_to_j2000_seconds_fractional(epoch),
         {:ok, second_of_day} <- Time.second_of_day(epoch),
         {:ok, day_of_year} <- Time.day_of_year(epoch) do
      {:ok,
       Map.merge(models, %{
         epoch_index: Keyword.get(settings, :epoch_index, 0),
         observations: observations,
         t_rx_j2000_s: t_rx_j2000_s,
         t_rx_second_of_day_s: second_of_day,
         day_of_year: day_of_year,
         receive_epoch: receive_epoch,
         robust: settings[:robust]
       })}
    end
  end

  @doc "Check the options of a call that need no epoch."
  @spec check(keyword()) :: :ok | {:error, term()}
  def check(opts), do: with({:ok, _models} <- models(opts), do: :ok)

  @doc "The values of the model options, as the NIF takes them."
  @spec models(keyword()) :: {:ok, map()} | {:error, term()}
  def models(opts) do
    with {:ok, ionosphere} <- boolean(:ionosphere, applied?(opts, :ionosphere)),
         {:ok, troposphere} <- boolean(:troposphere, applied?(opts, :troposphere)),
         {:ok, galileo_model} <- galileo_model(opts),
         {:ok, arithmetic} <- member(opts, :nequick_g_arithmetic, [:exact, :fast]),
         {:ok, variance_model} <- member(opts, :sbas_iono_variance_model, [:do229, :rtklib_age_scaled, nil]),
         {:ok, troposphere_model} <- member(opts, :troposphere_model, [:rtklib, :saastamoinen_niell]),
         {:ok, qzss_clock} <- member(opts, :qzss_clock, [:gps, :separate]),
         {:ok, pseudorange_code} <- pseudorange_code_option(opts),
         {:ok, beidou_klobuchar} <- beidou_klobuchar(opts[:beidou_klobuchar]),
         {:ok, galileo_nequick} <- galileo_nequick(opts[:galileo_nequick]),
         {:ok, grid} <- sbas_iono_grid(opts[:sbas_iono_grid]),
         :ok <- ionosphere_in_use(opts, ionosphere),
         :ok <- troposphere_in_use(opts, troposphere),
         {:ok, klobuchar} <- klobuchar(opts, ionosphere),
         {:ok, met} <- surface_met(opts),
         {:ok, glonass_channels} <- glonass_channels(opts),
         {:ok, initial_guess} <- tuple4(Keyword.get(opts, :initial_guess, @default_initial_guess), :initial_guess) do
      {:ok,
       %{
         initial_guess: initial_guess,
         ionosphere: ionosphere,
         troposphere: troposphere,
         klobuchar: klobuchar,
         beidou_klobuchar: beidou_klobuchar,
         galileo: galileo_nequick || galileo_model,
         nequick_g_arithmetic: arithmetic,
         sbas_iono_grid: grid,
         sbas_iono_variance_model: variance_model,
         met: met,
         glonass_channels: glonass_channels,
         pseudorange_code: pseudorange_code,
         qzss_clock: qzss_clock,
         troposphere_model: troposphere_model
       }}
    end
  end

  @doc "The options that belong to one correction."
  @spec settings_of(:ionosphere | :troposphere) :: [atom()]
  def settings_of(:ionosphere), do: @ionosphere_options
  def settings_of(:troposphere), do: @troposphere_options

  # --- the atmosphere -------------------------------------------------------

  @doc "Whether a solve with these options corrects the ionosphere or the troposphere."
  @spec applied?(keyword(), :ionosphere | :troposphere) :: term()
  def applied?(opts, correction), do: Keyword.get(opts, correction, CoreDefaults.get(:corrections, correction))

  # Refuses the settings of the ionosphere that `opts` state for nothing. Data of a
  # correction that the caller switches off may stay in place, except the coefficients
  # of BeiDou.
  defp ionosphere_in_use(opts, false) do
    if opts[:beidou_klobuchar] == nil,
      do: :ok,
      else: {:error, {:option_requires, :beidou_klobuchar, :ionosphere}}
  end

  defp ionosphere_in_use(opts, true) do
    cond do
      opts[:pseudorange_code] == :ionosphere_free ->
        {:error, {:incompatible_options, [:pseudorange_code, :ionosphere]}}

      opts[:galileo_ionosphere] == :gps_klobuchar and opts[:galileo_nequick] != nil ->
        {:error, {:incompatible_options, [:galileo_ionosphere, :galileo_nequick]}}

      true ->
        OptionKeys.idle(opts, with_defaults(idle_ionosphere(opts)))
    end
  end

  # A stated grid gives the whole ionosphere: a satellite outside it is left out of the solve.
  defp idle_ionosphere(opts) do
    cond do
      opts[:sbas_iono_grid] != nil -> [:nequick_g_arithmetic | @coefficients]
      opts[:galileo_ionosphere] == :gps_klobuchar -> [:nequick_g_arithmetic]
      true -> []
    end
  end

  defp troposphere_in_use(_opts, false), do: :ok

  # The RTKLIB troposphere has a standard atmosphere of its own.
  defp troposphere_in_use(opts, true) do
    if opts[:troposphere_model] == :rtklib do
      OptionKeys.idle(opts, @surface_met)
    else
      with {:ok, _stated?} <- CoreDefaults.solve_weather(opts), do: :ok
    end
  end

  # The settings that a solve with `opts` does not read, for an epoch that has them from
  # the call. The GLONASS channels are none of them: without the ionosphere they still
  # give the carrier of the variance that its missing correction adds.
  defp idle_atmosphere(opts) do
    ionosphere = if applied?(opts, :ionosphere) == false, do: @ionosphere_options, else: idle_ionosphere(opts)

    troposphere =
      cond do
        applied?(opts, :troposphere) == false -> @troposphere_options
        opts[:troposphere_model] == :rtklib -> @surface_met
        true -> []
      end

    ionosphere ++ troposphere
  end

  @doc """
  The options of one epoch: a setting of the whole call that this epoch switches off does
  not reach it, one the epoch states itself does.
  """
  @spec epoch_options(keyword(), keyword()) :: keyword()
  def epoch_options(opts, epoch_opts) do
    combined = Keyword.merge(opts, epoch_opts)
    Keyword.drop(combined, idle_atmosphere(combined) -- Keyword.keys(epoch_opts))
  end

  @doc """
  The options of the whole call without the settings that only some epochs use, and
  without those of a correction that every epoch switches off.
  """
  @spec common_options(keyword(), [keyword()]) :: keyword()
  def common_options(opts, epochs_opts) do
    epochs = Enum.map(epochs_opts, &Keyword.merge(opts, &1))
    used = Enum.flat_map(epochs, &(idle_atmosphere(opts) -- idle_atmosphere(&1)))

    off =
      for {switch, settings} <- [ionosphere: @ionosphere_options, troposphere: @troposphere_options],
          epochs != [] and Enum.all?(epochs, &(applied?(&1, switch) == false)),
          setting <- settings -- [:beidou_klobuchar],
          do: setting

    # An epoch may complete a set of values of the whole call, and is checked for that.
    completed =
      for values <- [@surface_met, @klobuchar],
          Enum.any?(epochs_opts, fn epoch -> Enum.any?(values, &(epoch[&1] != nil)) end),
          value <- values,
          do: value

    # The ionosphere-free code of the call may belong to epochs that switch the
    # correction off, each of which is checked.
    code =
      if opts[:pseudorange_code] == :ionosphere_free and epochs != [] and
           Enum.all?(epochs, &(&1[:pseudorange_code] != :ionosphere_free or applied?(&1, :ionosphere) == false)),
         do: [:pseudorange_code],
         else: []

    Keyword.drop(opts, used ++ off ++ completed ++ code)
  end

  # --- the values -----------------------------------------------------------

  defp boolean(key, value), do: Terms.boolean(value, fn _ -> {:invalid_option, key} end)

  defp member(opts, key, values) do
    value = Keyword.get(opts, key, defaults()[key])
    if value in values, do: {:ok, value}, else: {:error, {:invalid_option, key}}
  end

  defp galileo_model(opts), do: member(opts, :galileo_ionosphere, [:broadcast, :gps_klobuchar, :nequick_g])

  @doc "The `:qzss_clock` option."
  @spec qzss_clock_option(keyword()) :: {:ok, :gps | :separate} | {:error, term()}
  def qzss_clock_option(opts), do: member(opts, :qzss_clock, [:gps, :separate])

  @doc "The `:troposphere_model` option."
  @spec troposphere_model_option(keyword()) :: {:ok, atom()} | {:error, term()}
  def troposphere_model_option(opts), do: member(opts, :troposphere_model, [:rtklib, :saastamoinen_niell])

  @doc """
  The `:pseudorange_code` option: `:single_frequency` (the default), whose
  pseudoranges take the broadcast single-frequency group delay, or
  `:ionosphere_free`, which takes none.
  """
  @spec pseudorange_code_option(keyword()) ::
          {:ok, :single_frequency | :ionosphere_free} | {:error, {:invalid_option, :pseudorange_code}}
  def pseudorange_code_option(opts), do: member(opts, :pseudorange_code, [:single_frequency, :ionosphere_free])

  # The GPS coefficients, or nil for those of the source: `alpha` and `beta` belong
  # together, and eight zeros are what a message without coefficients has.
  defp klobuchar(opts, ionosphere) do
    with {:ok, alpha} <- optional_tuple4(opts, :klobuchar_alpha),
         {:ok, beta} <- optional_tuple4(opts, :klobuchar_beta) do
      case {alpha, beta} do
        {nil, nil} -> {:ok, nil}
        {nil, _beta} when ionosphere -> {:error, {:missing_field, :klobuchar_alpha}}
        {_alpha, nil} when ionosphere -> {:error, {:missing_field, :klobuchar_beta}}
        {alpha, beta} -> {:ok, stated_coefficients(alpha, beta)}
      end
    end
  end

  defp stated_coefficients(alpha, beta) when alpha == nil or beta == nil, do: nil
  defp stated_coefficients(alpha, beta) when alpha == @zeros and beta == @zeros, do: nil
  defp stated_coefficients(alpha, beta), do: {alpha, beta}

  defp beidou_klobuchar(nil), do: {:ok, nil}
  defp beidou_klobuchar(%{alpha: alpha, beta: beta}), do: beidou_klobuchar({alpha, beta})

  defp beidou_klobuchar({alpha, beta}) do
    with {:ok, alpha} <- tuple4(alpha, :beidou_klobuchar),
         {:ok, beta} <- tuple4(beta, :beidou_klobuchar),
         do: {:ok, {alpha, beta}}
  end

  defp beidou_klobuchar(_other), do: {:error, {:invalid_option, :beidou_klobuchar}}

  defp galileo_nequick(nil), do: {:ok, nil}
  defp galileo_nequick(%{ai0: ai0, ai1: ai1, ai2: ai2}), do: galileo_nequick({ai0, ai1, ai2})

  defp galileo_nequick({ai0, ai1, ai2}) do
    with {:ok, [ai0, ai1, ai2]} <-
           Numbers.finite_float_list([ai0, ai1, ai2], on_error: fn _ -> {:invalid_option, :galileo_nequick} end),
         do: {:ok, {ai0, ai1, ai2}}
  end

  defp galileo_nequick(_other), do: {:error, {:invalid_option, :galileo_nequick}}

  defp sbas_iono_grid(nil), do: {:ok, nil}
  defp sbas_iono_grid(%{__struct__: IonoGrid, handle: handle}) when is_reference(handle), do: {:ok, handle}
  defp sbas_iono_grid(_other), do: {:error, {:invalid_option, :sbas_iono_grid}}

  defp surface_met(opts) do
    with {:ok, pressure_hpa} <- met_value(opts, :pressure_hpa),
         {:ok, temperature_k} <- met_value(opts, :temperature_k),
         {:ok, relative_humidity} <- met_value(opts, :relative_humidity),
         do: {:ok, {pressure_hpa, temperature_k, relative_humidity}}
  end

  defp met_value(opts, key),
    do: Numbers.finite_float(CoreDefaults.surface_met(opts, key), on_error: fn _ -> {:invalid_option, key} end)

  defp optional_tuple4(opts, key), do: if(opts[key] == nil, do: {:ok, nil}, else: tuple4(opts[key], key))
  defp tuple4(value, key), do: Numbers.finite_tuple4(value, on_error: fn _ -> {:invalid_option, key} end)

  # The GLONASS FDMA channel map, `%{slot => channel}`. Slots are GLONASS PRNs
  # (`u8`) and channels are the FDMA `k` index decoded as `i8` at the NIF; only
  # the type/range that the NIF boundary can carry is enforced here. Whether a
  # channel is a *valid* GLONASS index ([-7, +6]) is the crate's concern; with
  # the ionosphere requested, an observed GLONASS satellite with an out-of-range
  # channel is reported in `rejected_sats` as `:ionosphere_carrier_unresolved`,
  # not an option error.
  # Returned as a `[{slot, channel}]` list (the codebase idiom for map NIF args).
  defp glonass_channels(opts) do
    channels = Keyword.get(opts, :glonass_channels, %{})

    if is_map(channels) and not is_struct(channels) and
         Enum.all?(channels, fn {slot, channel} -> slot in 0..255 and channel in -128..127 end),
       do: {:ok, Enum.sort(channels)},
       else: {:error, {:invalid_option, :glonass_channels}}
  end

  defp normalize_observations(observations) when is_list(observations) do
    observations
    |> Enum.reduce_while({:ok, []}, fn
      {sat, pr}, {:ok, acc} when is_binary(sat) ->
        case Numbers.finite_float(pr, on_error: fn _ -> :invalid_input end) do
          {:ok, pr_f} -> {:cont, {:ok, [{sat, pr_f} | acc]}}
          {:error, _} = err -> {:halt, err}
        end

      _other, _acc ->
        {:halt, {:error, :invalid_input}}
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      {:error, _} = err -> err
    end
  end

  defp normalize_observations(_other), do: {:error, :invalid_input}

  # --- the exact epoch ------------------------------------------------------

  defp exact_epoch(nil, _civil_epoch), do: {:ok, nil}

  defp exact_epoch(%ExactEpoch{handle: handle} = exact_epoch, civil_epoch) do
    with {:ok, label} <- civil_label(civil_epoch) do
      if ExactEpoch.compare(label, exact_epoch) == :equal,
        do: {:ok, handle},
        else: {:error, :epoch_label_mismatch}
    end
  end

  defp exact_epoch(_other, _civil_epoch), do: {:error, :invalid_exact_epoch}

  defp civil_label(
         %NaiveDateTime{year: year, month: month, day: day, hour: hour, minute: minute, second: second} = epoch
       ) do
    {microsecond, _precision} = epoch.microsecond
    ExactEpoch.from_civil(year, month, day, hour, minute, second + microsecond / 1_000_000)
  end

  defp civil_label({{year, month, day}, {hour, minute, second}}),
    do: ExactEpoch.from_civil(year, month, day, hour, minute, second)

  defp civil_label(_epoch), do: {:error, :invalid_epoch}

  # --- the policy of the solve ----------------------------------------------

  @doc "The `:with_geodetic` option."
  @spec with_geodetic(keyword()) :: {:ok, boolean()} | {:error, term()}
  def with_geodetic(opts),
    do: boolean(:with_geodetic, Keyword.get(opts, :with_geodetic, CoreDefaults.get(:positioning, :with_geodetic)))

  @doc "The limits of a solution and the count of its starts, for the NIF."
  @spec solve_policy(keyword()) :: {:ok, tuple(), pos_integer() | nil} | {:error, term()}
  def solve_policy(opts) do
    with {:ok, limits} <- limits(opts) do
      case coarse_search_count(opts[:coarse_search]) do
        :invalid -> {:error, {:invalid_option, :coarse_search}}
        count -> {:ok, limits, count}
      end
    end
  end

  @doc "The limits of a solution, for the NIF."
  @spec limits(keyword()) :: {:ok, tuple()} | {:error, term()}
  def limits(opts) do
    with {:ok, max_pdop} <- optional_positive(opts, :max_pdop),
         {:ok, max_gdop} <- optional_positive(opts, :max_gdop),
         {:ok, min_radius} <- optional_number(opts, :min_plausible_radius_m),
         {:ok, max_radius} <- optional_number(opts, :max_plausible_radius_m),
         {:ok, max_rms} <- optional_number(opts, :max_converged_residual_rms_m),
         do: {:ok, {max_pdop, max_gdop, min_radius, max_radius, max_rms}}
  end

  defp optional_number(opts, key) do
    if opts[key] == nil,
      do: {:ok, nil},
      else: Numbers.finite_float(opts[key], on_error: fn _ -> {:invalid_option, key} end)
  end

  defp optional_positive(opts, key) do
    case optional_number(opts, key) do
      {:ok, value} when is_float(value) and value <= 0.0 -> {:error, {:invalid_option, key}}
      result -> result
    end
  end

  @doc "The `:coarse_search` option as a count of starts, `nil` when off."
  @spec coarse_search_count(term()) :: pos_integer() | nil | :invalid
  def coarse_search_count(value)
  def coarse_search_count(nil), do: nil
  def coarse_search_count(false), do: nil
  def coarse_search_count(true), do: @default_coarse_seeds
  # A count that does not fit the core's `usize` is none.
  def coarse_search_count(n) when is_integer(n) and n >= 1, do: if(Numbers.fits_usize?(n), do: n, else: :invalid)

  def coarse_search_count(opts) when is_list(opts) do
    # Only a proper keyword list is the [seeds: n] form; any other list (a
    # charlist, a positional list) is an invalid request, not a default.
    if Keyword.keyword?(opts) and Enum.all?(Keyword.keys(opts), &(&1 == :seeds)),
      do: coarse_search_count(Keyword.get(OptionKeys.stated(opts), :seeds, true)),
      else: :invalid
  end

  def coarse_search_count(_other), do: :invalid

  @doc "The tuning of the reweighting for the NIF, `nil` without `huber: true`."
  @spec optional_huber_tuple(keyword()) :: {:ok, tuple() | nil} | {:error, term()}
  def optional_huber_tuple(opts) do
    case Keyword.get(opts, :huber, false) do
      false -> with :ok <- OptionKeys.idle(opts, with_defaults(@huber_tuning_options)), do: {:ok, nil}
      true -> huber_tuple(opts)
      _other -> {:error, {:invalid_option, :huber}}
    end
  end

  @doc "The tuning of the reweighting, checked before the solve."
  @spec huber_tuple(keyword()) :: {:ok, tuple()} | {:error, term()}
  def huber_tuple(opts) do
    with {:ok, huber_k} <- huber_number(opts, :huber_k),
         {:ok, huber_sigma} <- huber_number(opts, :huber_sigma),
         {:ok, huber_max_iter} <- huber_count(opts, :huber_max_iter),
         {:ok, huber_outer_tol_m} <- huber_number(opts, :huber_outer_tol_m),
         do: {:ok, {huber_k, huber_sigma, huber_max_iter, huber_outer_tol_m}}
  end

  # A positive number that a double holds, which is what the core accepts. BEAM
  # integers are unbounded, so an integer above the largest double is refused
  # here instead of raising in the float conversion.
  defp huber_number(opts, key) do
    case Numbers.finite_float(Keyword.get(opts, key, CoreDefaults.get(:robust, key))) do
      {:ok, value} when value > 0.0 -> {:ok, value}
      _ -> {:error, {:invalid_option, key}}
    end
  end

  # A positive integer that fits the core's iteration count, a `usize`.
  defp huber_count(opts, key) do
    value = Keyword.get(opts, key, CoreDefaults.get(:robust, key))

    if is_integer(value) and value > 0 and Numbers.fits_usize?(value),
      do: {:ok, value},
      else: {:error, {:invalid_option, key}}
  end

  # --- refusals -------------------------------------------------------------

  @doc "Refuse options that a solve has no way to take, unless they state the default."
  @spec refuse_stated(keyword(), [atom()]) :: :ok | {:error, term()}
  def refuse_stated(opts, keys), do: OptionKeys.idle(opts, with_defaults(keys), :unsupported_option)

  @doc "`opts` without those of `keys` that state the default."
  @spec drop_defaults(term(), [atom()]) :: term()
  def drop_defaults(opts, keys) do
    if Keyword.keyword?(opts) do
      defaults = defaults()
      Enum.reject(opts, fn {key, value} -> key in keys and OptionKeys.agrees?(value, defaults[key]) end)
    else
      opts
    end
  end

  @doc "The names with the default of each, `nil` for one without a default."
  @spec with_defaults([atom()]) :: [{atom(), term()}]
  def with_defaults(keys) do
    defaults = defaults()
    Enum.map(keys, &{&1, defaults[&1]})
  end

  defp defaults do
    variance = CoreDefaults.group(:variance)

    [
      klobuchar_alpha: @zeros,
      klobuchar_beta: @zeros,
      galileo_ionosphere: :broadcast,
      nequick_g_arithmetic: :exact,
      pseudorange_code: :single_frequency,
      qzss_clock: :gps,
      beidou_if_bias_corrected: false,
      huber: false,
      robust: false,
      coarse_search: false,
      unsafe_unit_weights: false,
      a: variance.a_m,
      b: variance.b_m,
      cn0_scale: variance.cn0_scale_m2,
      model: :elevation
    ] ++ Enum.flat_map([:corrections, :positioning, :robust, :fde], &CoreDefaults.settings/1)
  end
end

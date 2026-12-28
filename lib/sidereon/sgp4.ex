defmodule Sidereon.SGP4 do
  @moduledoc """
  SGP4/SDP4 orbit propagation from Two-Line Element sets.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.Elements
  alias Sidereon.NifCall
  alias Sidereon.SGP4.DecayLatch
  alias Sidereon.TemeState
  alias Sidereon.UtcDateTime
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.OptionKeys
  alias Sidereon.Validation.Terms

  defmodule FitOmmHeader do
    @moduledoc """
    Header for a fitted CCSDS OMM. `creation_date` is the message creation
    date and `originator` is its producing organization. Values compare structurally.
    """
    @enforce_keys [
      :creation_date,
      :originator
    ]
    defstruct [
      :creation_date,
      :originator
    ]

    @type t :: %__MODULE__{
            creation_date: String.t(),
            originator: String.t()
          }
  end

  defmodule Fit do
    @moduledoc """
    Result of inverse SGP4 TLE fitting.

    `omm_kvn` uses the lenient OMM writer so that it can represent a fit
    without a CCSDS header. Supply `FitOmmHeader` to include that header.
    """
    @enforce_keys [
      :elements,
      :omm,
      :line1,
      :line2,
      :omm_kvn,
      :omm_exact_sgp4_epoch,
      :omm_quantize_tle_derived_fields,
      :stats
    ]
    defstruct [
      :elements,
      :omm,
      :line1,
      :line2,
      :omm_kvn,
      :omm_exact_sgp4_epoch,
      :omm_quantize_tle_derived_fields,
      :stats
    ]

    @type t :: %__MODULE__{
            elements: map(),
            omm: map(),
            line1: String.t(),
            line2: String.t(),
            omm_kvn: String.t() | nil,
            omm_exact_sgp4_epoch: {float(), float()} | nil,
            omm_quantize_tle_derived_fields: boolean(),
            stats: map()
          }
  end

  @required_float_fields [
    :bstar,
    :eccentricity,
    :arg_perigee_deg,
    :inclination_deg,
    :mean_anomaly_deg,
    :mean_motion,
    :raan_deg
  ]

  @type element_error ::
          {:missing_field, atom()}
          | {:invalid_field, atom(), term()}

  @type propagation_error ::
          element_error()
          | String.t()
          | {:nif_error, String.t()}

  @typedoc "A UTC instant, as a `DateTime` or as the Julian date `{whole, fraction}`."
  @type utc_time :: DateTime.t() | {number(), number()}

  @doc """
  Propagate a TLE to a UTC instant, returning a TEME state vector.

  The instant is a `DateTime` or a Julian date `{whole, fraction}`, whose parts go to SGP4
  as they are. A `DateTime` gets the parts that Skyfield gives it. The elements are passed
  as individual fields, so this works for both TLE and OMM inputs.

  ## Options

    * `:opsmode` - `:improved` (default) or `:afspc`, for the output of systems that run
      that mode.

  Returns `{:ok, %Sidereon.TemeState{}}` with position in km and velocity in km/s,
  or `{:error, reason}`.
  """
  @spec propagate(Elements.t(), utc_time(), keyword()) ::
          {:ok, TemeState.t()} | {:error, propagation_error() | term()}
  @option_keys [:opsmode]
  def propagate(%Elements{} = tle, time, opts \\ []) do
    with {:ok, [state]} <- propagate_many(tle, [time], opts), do: {:ok, state}
  end

  @doc """
  Propagate a TLE to several UTC instants, returning one TEME state for each.

  Takes the instants and the option of `propagate/3` and gives the same states, with the
  elements initialized once. The first instant that SGP4 refuses is the error of the call.
  """
  @spec propagate_many(Elements.t(), [utc_time()], keyword()) ::
          {:ok, [TemeState.t()]} | {:error, propagation_error() | term()}
  @option_keys [:opsmode]
  def propagate_many(%Elements{} = tle, times, opts \\ []) when is_list(times) do
    with {:ok, opsmode} <- stated_opsmode(opts),
         {:ok, dates} <- julian_dates(times),
         {:ok, elements_map} <- to_nif_elements_map(tle),
         {:ok, states} <- Sidereon.NIF.sgp4_propagate_jd(elements_map, dates, opsmode),
         do: decode_arc({:ok, states})
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp stated_opsmode(opts) do
    case opsmode_option(opts) do
      opsmode when opsmode in [:improved, :afspc] -> {:ok, opsmode}
      _other -> {:error, {:invalid_option, :opsmode}}
    end
  end

  defp julian_dates(times) do
    times
    |> Enum.reduce_while({:ok, []}, fn time, {:ok, dates} ->
      case julian_date(time) do
        {:ok, date} -> {:cont, {:ok, [date | dates]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> then(fn result -> with {:ok, dates} <- result, do: {:ok, Enum.reverse(dates)} end)
  end

  defp julian_date(%DateTime{} = datetime) do
    {:ok, datetime |> DateTime.to_unix(:microsecond) |> Sidereon.NIF.sgp4_julian_date()}
  end

  defp julian_date({whole, fraction} = date) do
    Numbers.finite_pair({whole, fraction}, on_error: fn _ -> {:invalid_julian_date, date} end)
  end

  defp julian_date(other), do: {:error, {:invalid_field, :datetime, other}}

  @doc """
  Propagate many satellites across a shared list of times, in one NIF call.

  Each time is **minutes since that satellite's own epoch** (the core batch
  convention), so element `i` of the result is the arc for `satellites |> Enum.at(i)`
  evaluated at every offset in `times_minutes`. This is the throughput primitive
  over `sidereon_core::astro::sgp4::propagate_batch`; one bad satellite never
  collapses the batch.

  `satellites` is a list of `%Sidereon.Elements{}`. Options:

    * `:opsmode` - `:improved` (default) or `:afspc`.
    * `:parallel` - when `true`, the default, fans the per-satellite arcs across a
      thread pool; the results are bit-identical to the serial path.

  Returns `{:ok, arcs}` where each arc is `{:ok, [%Sidereon.TemeState{}, ...]}`
  (one state per time, in order) or `{:error, reason}` for a satellite that failed
  to propagate. Returns `{:error, {:invalid_elements, index, reason}}` if an input
  element set cannot be marshalled.
  """
  @spec propagate_batch([Elements.t()], [number()], keyword()) ::
          {:ok, [{:ok, [TemeState.t()]} | {:error, term()}]} | {:error, term()}
  @option_keys [:opsmode, :parallel]
  def propagate_batch(satellites, times_minutes, opts \\ []) when is_list(satellites) and is_list(times_minutes) do
    opsmode = opsmode_option(opts)
    parallel? = Keyword.get(opts, :parallel, CoreDefaults.get(:batch, :parallel))

    with {:ok, maps} <- to_nif_elements_maps(satellites) do
      times = Enum.map(times_minutes, &(&1 / 1.0))

      result =
        if parallel? do
          Sidereon.NIF.sgp4_propagate_batch_parallel(maps, times, opsmode)
        else
          Sidereon.NIF.sgp4_propagate_batch(maps, times, opsmode)
        end

      case result do
        {:ok, arcs} -> {:ok, Enum.map(arcs, &decode_arc/1)}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  @doc """
  Propagate many satellites to the same UTC instants, in one NIF call.

  `datetimes` is a list of `DateTime`s. The options and the result are those of
  `propagate_batch/3`, and each state is the one that `propagate/3` gives.
  """
  @spec propagate_batch_at([Elements.t()], [DateTime.t()], keyword()) ::
          {:ok, [{:ok, [TemeState.t()]} | {:error, term()}]} | {:error, term()}
  @option_keys [:opsmode, :parallel]
  def propagate_batch_at(satellites, datetimes, opts \\ []) when is_list(satellites) and is_list(datetimes) do
    with {:ok, opsmode} <- stated_opsmode(opts),
         {:ok, parallel} <-
           Terms.boolean(
             Keyword.get(opts, :parallel, CoreDefaults.get(:batch, :parallel)),
             fn _ -> {:invalid_option, :parallel} end
           ),
         :ok <- all_datetimes(datetimes),
         {:ok, maps} <- to_nif_elements_maps(satellites),
         instants = Enum.map(datetimes, &UtcDateTime.to_nif_tuple/1),
         {:ok, arcs} <- Sidereon.NIF.sgp4_propagate_utc_batch(maps, instants, opsmode, parallel) do
      {:ok, Enum.map(arcs, &decode_arc/1)}
    else
      # An element set that SGP4 refuses.
      {:error, index, reason} -> {:error, {:invalid_elements, index, reason}}
      {:error, _reason} = error -> error
    end
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp all_datetimes(datetimes) do
    case Enum.find(datetimes, &(not is_struct(&1, DateTime))) do
      nil -> :ok
      other -> {:error, {:invalid_field, :datetimes, other}}
    end
  end

  @doc """
  Propagate one satellite through a stateful decay latch over ordered offsets.

  `times` are minutes since the TLE epoch, negative ones before it, or UTC Julian dates
  `{whole, fraction}`. The result has one entry for each. After the first failure that means decay, every offset at least
  as far from the epoch in the same direction of time is
  `{:error, {:decayed, first_minutes, requested_minutes}}`, where SGP4 on its own can give
  a state again.

  ## Options

    * `:opsmode` - `:improved` (default) or `:afspc`.
    * `:decay_latch` - a `Sidereon.SGP4.DecayLatch` that keeps the decay for later calls.
      Without one the latch lasts for this call.
  """
  @spec propagate_with_decay_latch(Elements.t(), [number() | {number(), number()}], keyword()) ::
          {:ok, [{:ok, TemeState.t()} | {:error, term()}]} | {:error, term()}
  @option_keys [:decay_latch, :opsmode]
  def propagate_with_decay_latch(%Elements{} = tle, times, opts \\ []) when is_list(times) do
    opsmode = opsmode_option(opts)

    with {:ok, latch} <- decay_latch(opts[:decay_latch]),
         {:ok, elements_map} <- to_nif_elements_map(tle),
         {:ok, times} <- latched_times(times),
         {:ok, results} <- Sidereon.NIF.sgp4_propagate_with_decay_latch(elements_map, times, opsmode, latch) do
      {:ok, Enum.map(results, &decode_latched_result/1)}
    end
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp latched_times(times) do
    times
    |> Enum.reduce_while({:ok, []}, fn time, {:ok, terms} ->
      case latched_time(time) do
        {:ok, term} -> {:cont, {:ok, [term | terms]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> then(fn result -> with {:ok, terms} <- result, do: {:ok, Enum.reverse(terms)} end)
  end

  defp latched_time({_whole, _fraction} = date), do: julian_date(date)
  defp latched_time(minutes), do: Numbers.finite_float(minutes, on_error: fn _ -> {:invalid_field, :times, minutes} end)

  defp decay_latch(nil), do: {:ok, nil}
  defp decay_latch(%DecayLatch{handle: handle}), do: {:ok, handle}
  defp decay_latch(_other), do: {:error, {:invalid_option, :decay_latch}}

  @doc """
  Fit a TLE to TEME position samples using the core inverse-SGP4 solver.

  Set `:omm_header` to a `FitOmmHeader` to supply the CCSDS
  header for the fitted OMM. The core validates the header and object metadata.

  `:subproblem` is the trust-region step, `:minpack_lmpar` (default) or `:scipy`. The
  minimum is the same, the last digits differ.
  """
  @spec fit_tle([map()], keyword()) :: {:ok, Fit.t()} | {:error, term()}
  @option_keys [
    :bstar_seed,
    :epoch,
    :f_scale,
    :fit_bstar,
    :ftol,
    :gtol,
    :loss,
    :max_nfev,
    :metadata,
    :omm_header,
    :opsmode,
    :subproblem,
    :use_velocity,
    :velocity_weight_s,
    :weights,
    :x_scale,
    :xtol
  ]
  def fit_tle(samples, opts \\ []) when is_list(samples) do
    with :ok <- fit_settings_in_use(opts), do: run_fit(samples, opts)
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sgp4_fit_tle)
  end

  # A linear loss has no scale, and a fit without velocities has no weight for them.
  defp fit_settings_in_use(opts) do
    loss =
      if Keyword.get(opts, :loss, :linear) == :linear, do: [f_scale: CoreDefaults.get(:tle_fit, :f_scale)], else: []

    velocity =
      if Keyword.get(opts, :use_velocity, CoreDefaults.get(:tle_fit, :use_velocity)), do: [], else: [:velocity_weight_s]

    metadata = Keyword.get(opts, :metadata, [])

    with :ok <- OptionKeys.idle(opts, loss ++ velocity),
         {:ok, _subproblem} <- CoreDefaults.subproblem(opts),
         do: OptionKeys.check(metadata, Map.keys(CoreDefaults.group(:tle_metadata)), true)
  end

  defp run_fit(samples, opts) do
    case Sidereon.NIF.sgp4_fit_tle(Enum.map(samples, &fit_sample/1), fit_config(opts)) do
      {:ok, fit} ->
        {:ok, decode_fit(fit)}

      {:error, {:did_not_converge, {:omm_kvn, reason, fit}}} ->
        {:error, {:did_not_converge, {:omm_kvn, reason, decode_fit(fit)}}}

      {:error, {:did_not_converge, fit}} ->
        {:error, {:did_not_converge, decode_fit(fit)}}

      {:error, {:omm_kvn, reason, fit}} ->
        {:error, {:omm_kvn, reason, decode_fit(fit)}}

      {:error, _reason} = err ->
        err
    end
  end

  defp to_nif_elements_maps(satellites) do
    satellites
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {sat, index}, {:ok, acc} ->
      case to_nif_elements_map(sat) do
        {:ok, map} -> {:cont, {:ok, [map | acc]}}
        {:error, reason} -> {:halt, {:error, {:invalid_elements, index, reason}}}
      end
    end)
    |> case do
      {:ok, maps} -> {:ok, Enum.reverse(maps)}
      {:error, _} = err -> err
    end
  end

  defp decode_arc({:ok, states}) do
    {:ok, Enum.map(states, fn {position, velocity} -> %TemeState{position: position, velocity: velocity} end)}
  end

  defp decode_arc({:error, reason}), do: {:error, reason}

  defp decode_latched_result({:ok, {position, velocity}}) do
    {:ok, %TemeState{position: position, velocity: velocity}}
  end

  defp decode_latched_result({:error, {:decayed, first_failing_minutes, requested_minutes}}) do
    {:error, {:decayed, first_failing_minutes, requested_minutes}}
  end

  defp decode_latched_result({:error, reason}), do: {:error, reason}

  defp fit_sample(sample) do
    %{
      epoch: epoch_jd(Map.fetch!(sample, :epoch)),
      position_teme_km: vec3(Map.fetch!(sample, :position_teme_km)),
      velocity_teme_km_s: optional_vec3(Map.get(sample, :velocity_teme_km_s))
    }
  end

  defp fit_config(opts) do
    {epoch_kind, epoch_jd, epoch_sample} = fit_epoch(Keyword.get(opts, :epoch, :midpoint))
    {x_scale_kind, x_scale_values} = x_scale(Keyword.get(opts, :x_scale, :default))
    {:ok, subproblem} = CoreDefaults.subproblem(opts)

    %{
      epoch_kind: epoch_kind,
      epoch_jd: epoch_jd,
      epoch_sample: epoch_sample,
      fit_bstar: Keyword.get(opts, :fit_bstar, CoreDefaults.get(:tle_fit, :fit_bstar)),
      bstar_seed: Keyword.get(opts, :bstar_seed, CoreDefaults.get(:tle_fit, :bstar_seed)) / 1.0,
      use_velocity: Keyword.get(opts, :use_velocity, CoreDefaults.get(:tle_fit, :use_velocity)),
      velocity_weight_s: optional_float(Keyword.get(opts, :velocity_weight_s)),
      weights: optional_float_list(Keyword.get(opts, :weights)),
      opsmode: opts |> opsmode_option() |> to_string(),
      ftol: optional_float(Keyword.get(opts, :ftol)),
      xtol: optional_float(Keyword.get(opts, :xtol)),
      gtol: optional_float(Keyword.get(opts, :gtol)),
      max_nfev: Keyword.get(opts, :max_nfev),
      x_scale_kind: x_scale_kind,
      x_scale_values: x_scale_values,
      loss: Keyword.get(opts, :loss, :linear) |> to_string(),
      f_scale: Keyword.get(opts, :f_scale, CoreDefaults.get(:tle_fit, :f_scale)) / 1.0,
      subproblem: subproblem,
      metadata: fit_metadata(Keyword.get(opts, :metadata, [])),
      omm_header: fit_omm_header(Keyword.get(opts, :omm_header))
    }
  end

  defp fit_omm_header(nil), do: nil
  defp fit_omm_header(%FitOmmHeader{creation_date: date, originator: originator}), do: {date, originator}

  defp decode_fit(fit) do
    %Fit{
      elements: fit.elements,
      omm: fit.omm,
      line1: fit.line1,
      line2: fit.line2,
      omm_kvn: fit.omm_kvn,
      omm_exact_sgp4_epoch: fit.omm_exact_sgp4_epoch,
      omm_quantize_tle_derived_fields: fit.omm_quantize_tle_derived_fields,
      stats: fit.stats
    }
  end

  defp fit_epoch(:midpoint), do: {"midpoint", nil, nil}
  defp fit_epoch(:first), do: {"first", nil, nil}
  defp fit_epoch(:last), do: {"last", nil, nil}
  defp fit_epoch({:sample, index}), do: {"sample", nil, index}
  defp fit_epoch({:jd, jd}), do: {"jd", epoch_jd(jd), nil}

  defp x_scale(:default), do: {"default", nil}
  defp x_scale(:unit), do: {"unit", nil}
  defp x_scale(:jac), do: {"jac", nil}
  defp x_scale({:values, values}), do: {"values", Enum.map(values, &(&1 / 1.0))}

  defp fit_metadata(metadata) do
    defaults = CoreDefaults.group(:tle_metadata)
    metadata = if is_struct(metadata), do: metadata, else: metadata |> OptionKeys.stated() |> Map.new()

    %{
      catalog_number: get_opt(metadata, :catalog_number, defaults.catalog_number),
      classification: get_opt(metadata, :classification, defaults.classification),
      international_designator: get_opt(metadata, :international_designator, defaults.international_designator),
      element_set_number: get_opt(metadata, :element_set_number, defaults.element_set_number),
      rev_at_epoch: get_opt(metadata, :rev_at_epoch, defaults.rev_at_epoch),
      object_name: get_opt(metadata, :object_name, defaults.object_name)
    }
  end

  defp get_opt(opts, key, default) when is_list(opts), do: Keyword.get(opts, key, default)
  defp get_opt(opts, key, default) when is_map(opts), do: Map.get(opts, key, default)

  defp epoch_jd({whole, fraction}), do: {whole / 1.0, fraction / 1.0}
  defp vec3({x, y, z}), do: {x / 1.0, y / 1.0, z / 1.0}
  defp optional_vec3(nil), do: nil
  defp optional_vec3(value), do: vec3(value)
  defp optional_float(nil), do: nil
  defp optional_float(value), do: value / 1.0
  defp optional_float_list(nil), do: nil
  defp optional_float_list(values), do: Enum.map(values, &(&1 / 1.0))

  # The `:opsmode` of an option list as given, or the engine's default when the
  # caller states none.
  @doc false
  @spec opsmode_option(keyword()) :: term()
  def opsmode_option(opts) do
    case Keyword.fetch(opts, :opsmode) do
      {:ok, opsmode} -> opsmode
      :error -> Sidereon.NIF.sgp4_default_opsmode()
    end
  end

  @doc false
  @spec to_nif_elements_map(Elements.t()) :: {:ok, map()} | {:error, element_error()}
  def to_nif_elements_map(%Elements{} = tle) do
    with {:ok, fields} <- validate_elements(tle) do
      epoch = UtcDateTime.to_utc(fields.epoch)
      year = epoch.year

      epochdays =
        Sidereon.NIF.civil_day_of_year(
          year,
          epoch.month,
          epoch.day,
          epoch.hour,
          epoch.minute,
          epoch.second + elem(epoch.microsecond, 0) / 1_000_000
        )

      {:ok,
       %{
         catalog_number: fields.catalog_number,
         ephemeris_type: fields.ephemeris_type,
         epoch_jd: epoch_jd_term(tle.epoch_jd),
         omm_epoch_days: tle.omm_epoch_days,
         bstar: fields.bstar,
         mean_motion_dot: fields.mean_motion_dot,
         mean_motion_double_dot: fields.mean_motion_double_dot,
         eccentricity: fields.eccentricity,
         arg_perigee_deg: fields.arg_perigee_deg,
         inclination_deg: fields.inclination_deg,
         mean_anomaly_deg: fields.mean_anomaly_deg,
         mean_motion: fields.mean_motion,
         raan_deg: fields.raan_deg,
         epoch_year: year,
         epochdays: epochdays
       }}
    end
  end

  # The core's split Julian date of the epoch, which the native side uses in
  # place of the epoch year and day when set.
  defp epoch_jd_term(nil), do: nil

  defp epoch_jd_term(%{jd_whole: whole, jd_fraction: fraction}) when is_number(whole) and is_number(fraction),
    do: {whole / 1.0, fraction / 1.0}

  @doc false
  @spec validate_elements(Elements.t()) :: {:ok, map()} | {:error, element_error()}
  def validate_elements(%Elements{} = tle) do
    with {:ok, epoch} <- required_datetime(tle, :epoch),
         {:ok, catalog_number} <- catalog_number_field(tle, :catalog_number),
         {:ok, ephemeris_type} <- optional_ephemeris_type(tle, :ephemeris_type),
         {:ok, floats} <- required_float_fields(tle) do
      {:ok, Map.merge(%{epoch: epoch, catalog_number: catalog_number, ephemeris_type: ephemeris_type}, floats)}
    end
  end

  defp optional_ephemeris_type(tle, field) do
    case Map.fetch!(tle, field) do
      nil -> {:ok, nil}
      value when is_integer(value) -> {:ok, value}
      value -> {:error, {:invalid_field, field, value}}
    end
  end

  defp required_datetime(tle, field) do
    case Map.fetch!(tle, field) do
      nil -> {:error, {:missing_field, field}}
      %DateTime{} = datetime -> {:ok, datetime}
      value -> {:error, {:invalid_field, field, value}}
    end
  end

  defp catalog_number_field(tle, field) do
    case Map.fetch!(tle, field) do
      # SGP4 propagates without a catalog number; elements whose source states
      # none carry `nil`.
      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        catalog_number = String.trim(value)

        if catalog_number == "" do
          {:error, {:invalid_field, field, value}}
        else
          {:ok, catalog_number}
        end

      value ->
        {:error, {:invalid_field, field, value}}
    end
  end

  # SGP4 stores the mean-motion derivatives with the element set but does not
  # propagate with them, so an unstated derivative (`nil`) is carried as unstated
  # and propagates exactly as a stated zero does.
  @optional_float_fields [:mean_motion_dot, :mean_motion_double_dot]

  defp required_float_fields(tle) do
    optional =
      Enum.reduce_while(@optional_float_fields, {:ok, %{}}, fn field, {:ok, acc} ->
        case Map.fetch!(tle, field) do
          nil -> {:cont, {:ok, Map.put(acc, field, nil)}}
          value when is_float(value) -> {:cont, {:ok, Map.put(acc, field, value)}}
          value when is_integer(value) -> {:cont, {:ok, Map.put(acc, field, value * 1.0)}}
          value -> {:halt, {:error, {:invalid_field, field, value}}}
        end
      end)

    with {:ok, optional} <- optional do
      required_float_fields(tle, optional)
    end
  end

  defp required_float_fields(tle, initial) do
    Enum.reduce_while(@required_float_fields, {:ok, initial}, fn field, {:ok, acc} ->
      case required_float(tle, field) do
        {:ok, value} -> {:cont, {:ok, Map.put(acc, field, value)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp required_float(tle, field) do
    case Map.fetch!(tle, field) do
      nil -> {:error, {:missing_field, field}}
      value when is_float(value) -> {:ok, value}
      value when is_integer(value) -> {:ok, value * 1.0}
      value -> {:error, {:invalid_field, field, value}}
    end
  end
end

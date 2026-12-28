defmodule Sidereon.Passes do
  @moduledoc """
  Satellite pass prediction over a ground station.

  Finds time windows when a satellite is above the local horizon (or a
  minimum elevation threshold) as seen from a ground station. The pass-search
  orchestration and coordinate math live in the Rust core; this module keeps
  the public Sidereon API shape.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.Elements
  alias Sidereon.ExactPass
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.LookAngle
  alias Sidereon.NIF
  alias Sidereon.SGP4
  alias Sidereon.UtcDateTime
  alias Sidereon.Validation.{NativeResult, Numbers, Options, Terms}

  @allowed_options [:min_elevation, :elevation_mask_deg, :step_seconds, :time_tolerance_seconds, :opsmode]
  @allowed_opsmodes [:afspc, :improved]
  @allowed_validity_modes [:strict, :permissive]
  @exact_pass_options [
    :elevation_mask_deg,
    :min_elevation,
    :step_seconds,
    :coarse_step_seconds,
    :time_tolerance_seconds,
    :opsmode
  ]
  @exact_pass_validity_options [:validity | @exact_pass_options]
  @look_angle_instant_options [:opsmode]
  @look_angle_instant_validity_options [:opsmode, :validity]

  @type ground_station :: %{
          latitude: float(),
          longitude: float(),
          altitude_m: float()
        }

  @type pass :: Sidereon.Pass.t()
  @type exact_pass :: Sidereon.ExactPass.t()
  @type degrade_reason :: :before_coverage | :after_coverage | nil
  @type instant_input ::
          {:julian_date, String.t() | atom(), number(), number()}
          | {:nanos, String.t() | atom(), integer()}
          | {:utc_civil, integer(), integer(), integer(), integer(), integer(), number()}
          | DateTime.t()
          | NaiveDateTime.t()
          | tuple()

  @type predict_error ::
          SGP4.element_error()
          | {:missing_field, atom()}
          | {:invalid_field, atom(), term()}
          | {:invalid_option, term()}
          | {:invalid_input, String.t() | atom(), String.t()}
          | {:invalid_input, atom(), atom()}
          | {:sgp4, integer()}
          | {:ut1_outside_coverage, :before_coverage | :after_coverage}
          | {:nif_error, String.t()}

  @doc """
  Predict visible passes of a satellite over a ground station.

  ## Parameters

    * `tle` - parsed `%Sidereon.Elements{}` struct
    * `ground_station` - `%{latitude: deg, longitude: deg, altitude_m: m}`
    * `start_time` - `DateTime.t()` beginning of the search window
    * `end_time` - `DateTime.t()` end of the search window
    * `opts` - keyword list
      * `:min_elevation` - minimum peak elevation in degrees to keep a pass
        (default `0.0`); filters passes by peak elevation after search while
        leaving rise/set at `:elevation_mask_deg`
      * `:elevation_mask_deg` - AOS/LOS elevation mask crossing in degrees
        (default `0.0`)
      * `:step_seconds` - maximum sampling interval in seconds (default `4320`)
      * `:time_tolerance_seconds` - event refinement tolerance in seconds
        (default `0.0`, which selects the orbital-period search)
      * `:opsmode` - SGP4 operation mode, `:improved` (default) or `:afspc`.
        The pass search builds the satellite with this opsmode, so passes are
        consistent with `Sidereon.look_angle/4` under the same opsmode.

  ## Returns

  `{:ok, passes}` with pass structs sorted by rise time:

      {:ok, [%Sidereon.Pass{
        rise: DateTime.t(),
        set: DateTime.t(),
        max_elevation: float(),       # degrees
        max_elevation_time: DateTime.t(),
        duration_seconds: float()
      }]}

  Returns `{:error, reason}` for malformed elements, station fields, options,
  or NIF boundary failures. Elements that are out of range give the field and the
  reason, such as `{:invalid_input, :eccentricity, "out of range"}`, and those that SGP4
  refuses its reason, among them `{:sgp4, 6}` for a satellite that decayed before the
  window. A window that ends
  before it starts gives `{:invalid_input, "end_time", "before start_time"}`; one with
  equal ends holds no pass. Use `predict!/5` for the raising form.

  With `:time_tolerance_seconds` `0.0`, the search also finds dips below the mask and
  short passes that lie between its samples; a dip separates two passes. Beside a crest
  between two samples it looks for them where the satellite makes at most six
  revolutions per day at apogee. Those of at most 0.5 s can be missed. With a positive
  tolerance, a dip or a pass between two samples of the scan is missed; a smaller
  `:step_seconds` finds it.

  A search takes at most `1.0e8` sampling steps, a century at one step a
  minute. One that needs more, because of the window, the step, the elevation mask,
  the mean motion or the eccentricity, returns an error.
  """
  @spec predict(Elements.t(), ground_station(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, [pass()]} | {:error, predict_error()}
  @option_keys [:elevation_mask_deg, :min_elevation, :opsmode, :step_seconds, :time_tolerance_seconds]
  def predict(tle, ground_station, start_time, end_time, opts \\ []) do
    with {:ok, %Elements{} = tle} <- validate_tle(tle),
         {:ok, %DateTime{} = start_time} <- validate_datetime(start_time, :start_time),
         {:ok, %DateTime{} = end_time} <- validate_datetime(end_time, :end_time),
         {:ok, station} <- validate_ground_station(ground_station),
         {:ok, options} <- validate_options(opts),
         {:ok, elements_map} <- SGP4.to_nif_elements_map(tle),
         {:ok, pass_terms} <-
           predict_with_elements(elements_map, station, start_time, end_time, options) do
      {:ok, Enum.map(pass_terms, &decode_pass/1)}
    end
  end

  @doc """
  Predict visible passes, raising `ArgumentError` on errors.
  """
  @spec predict!(Elements.t(), ground_station(), DateTime.t(), DateTime.t(), keyword()) ::
          [pass()]
  def predict!(tle, ground_station, start_time, end_time, opts \\ []) do
    case predict(tle, ground_station, start_time, end_time, opts) do
      {:ok, passes} -> passes
      {:error, reason} -> raise ArgumentError, "pass prediction failed: #{inspect(reason)}"
    end
  end

  @doc """
  Predict visible passes over a ground station, keeping full-precision event
  instants (`%Sidereon.ExactPass{}`).

  Runs the same pass search as `predict/5`, returning each event (`aos`,
  `culmination`, `los`) as a full-precision instant instead of projecting onto
  integer microseconds. The search finds and misses the same dips and short passes,
  as `predict/5` describes. Window-clipped boundary events are returned as exact UTC
  instants matching the window boundary.

  ## Options

    * `:elevation_mask_deg` - AOS/LOS elevation mask in degrees (default `0.0`).
      Unlike `:min_elevation`, this moves AOS/LOS to the mask crossings.
    * `:min_elevation` - optional peak-elevation filter in degrees; when set,
      passes whose `max_elevation_deg` is below this threshold are dropped.
    * `:coarse_step_seconds` or `:step_seconds` - maximum sampling interval in
      seconds (default `4320.0`). Passing both is refused as a conflicting option.
    * `:time_tolerance_seconds` - event refinement tolerance in seconds
      (default `0.0`, which selects the orbital-period search).
    * `:opsmode` - SGP4 operation mode, `:improved` (default, matching the
      engine) or `:afspc`.

  A search takes at most `1.0e8` sampling steps, a century at one step a
  minute. One that needs more, because of the window, the step, the elevation mask,
  the mean motion or the eccentricity, returns an error that names the field, such
  as `"end_time"`, `"coarse_step_seconds"` or `"elevation_mask_deg"`. Elements that
  SGP4 refuses and a window that ends before it starts are errors as in `predict/5`.

  Uses strict UT1 table coverage; call `predict_exact_with_validity/5` to pass
  `:validity`.
  """
  @spec predict_exact(
          Elements.t(),
          ground_station(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          keyword()
        ) :: {:ok, [exact_pass()]} | {:error, predict_error()}
  def predict_exact(tle, ground_station, start_time, end_time, opts \\ []) do
    with {:ok, %Elements{} = tle} <- validate_tle(tle),
         {:ok, start_tuple} <- Terms.utc_datetime_nif_tuple(start_time, &{:invalid_field, :start_time, &1}),
         {:ok, end_tuple} <- Terms.utc_datetime_nif_tuple(end_time, &{:invalid_field, :end_time, &1}),
         {:ok, station} <- validate_ground_station_finite(ground_station),
         {:ok, options} <- validate_exact_options(opts, false),
         {:ok, elements_map} <- SGP4.to_nif_elements_map(tle),
         {:ok, {pass_terms, _degraded}} <-
           predict_exact_with_elements(elements_map, station, start_tuple, end_tuple, options) do
      {:ok, Enum.map(pass_terms, &ExactPass.from_nif_tuple/1)}
    end
  end

  @doc """
  Predict full-precision visible passes, raising `ArgumentError` on errors.
  """
  @spec predict_exact!(
          Elements.t(),
          ground_station(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          keyword()
        ) :: [exact_pass()]
  def predict_exact!(tle, ground_station, start_time, end_time, opts \\ []) do
    case predict_exact(tle, ground_station, start_time, end_time, opts) do
      {:ok, passes} -> passes
      {:error, reason} -> raise ArgumentError, "exact pass prediction failed: #{inspect(reason)}"
    end
  end

  @doc """
  Predict full-precision visible passes under an explicit UT1 validity mode.

  Accepts all options of `predict_exact/5` plus `:validity` (`:strict` default,
  or `:permissive`). Returns `{:ok, %{passes: [ExactPass.t()], degraded: reason}}`
  where `degraded` is `nil`, `:before_coverage`, or `:after_coverage`.
  """
  @spec predict_exact_with_validity(
          Elements.t(),
          ground_station(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          keyword()
        ) ::
          {:ok, %{passes: [exact_pass()], degraded: degrade_reason()}}
          | {:error, predict_error()}
  def predict_exact_with_validity(tle, ground_station, start_time, end_time, opts \\ []) do
    with {:ok, %Elements{} = tle} <- validate_tle(tle),
         {:ok, start_tuple} <- Terms.utc_datetime_nif_tuple(start_time, &{:invalid_field, :start_time, &1}),
         {:ok, end_tuple} <- Terms.utc_datetime_nif_tuple(end_time, &{:invalid_field, :end_time, &1}),
         {:ok, station} <- validate_ground_station_finite(ground_station),
         {:ok, options} <- validate_exact_options(opts, true),
         {:ok, elements_map} <- SGP4.to_nif_elements_map(tle),
         {:ok, {pass_terms, degraded}} <-
           predict_exact_with_elements(elements_map, station, start_tuple, end_tuple, options) do
      {:ok, %{passes: Enum.map(pass_terms, &ExactPass.from_nif_tuple/1), degraded: degraded}}
    end
  end

  @doc """
  Convert a full-precision pass event instant into a UTC
  `Sidereon.GNSS.Time.RtklibEpoch` retaining whole J2000 seconds and the
  binary64 second fraction in `[0, 1)`.

  Accepts `{:julian_date, scale, jd_whole, fraction}`, `{:nanos, scale, nanos}`,
  `{:utc_civil, y, m, d, h, min, s}`, `DateTime`, `NaiveDateTime`, or UTC civil
  tuples. Returns `{:error, :unconvertible_pass_instant}` for instants during a
  leap second, before 1972 in leap-table scales, or outside the signed 64-bit
  second range.
  """
  @spec pass_instant_to_utc_epoch(instant_input()) ::
          {:ok, RtklibEpoch.t()} | {:error, term()}
  def pass_instant_to_utc_epoch(instant) do
    with {:ok, instant_term} <- Terms.gnss_instant(instant, &{:invalid_field, :instant, &1}),
         {:ok, handle} <- pass_instant_to_utc_epoch_nif(instant_term) do
      {:ok, RtklibEpoch.from_handle(handle)}
    end
  end

  @doc """
  Compute the topocentric look angle from a ground station to a satellite at a
  full-precision instant.

  Accepts the same instant forms as `pass_instant_to_utc_epoch/1` (including
  `ExactPass.aos`, `culmination`, and `los`).

  ## Options

    * `:opsmode` - SGP4 operation mode, `:improved` (default, matching the
      engine) or `:afspc`.

  Uses strict UT1 table coverage; call `look_angle_at_instant_with_validity/4`
  to pass `:validity`.
  """
  @spec look_angle_at_instant(Elements.t(), instant_input(), ground_station(), keyword()) ::
          {:ok, LookAngle.t()} | {:error, term()}
  def look_angle_at_instant(tle, instant, ground_station, opts \\ []) do
    with {:ok, %Elements{} = tle} <- validate_tle(tle),
         {:ok, instant_term} <- Terms.gnss_instant(instant, &{:invalid_field, :instant, &1}),
         {:ok, station} <- validate_ground_station_finite(ground_station),
         {:ok, options} <- validate_look_angle_instant_options(opts, false),
         {:ok, elements_map} <- SGP4.to_nif_elements_map(tle),
         {:ok, {{azimuth, elevation, range_km}, _degraded}} <-
           look_angle_at_instant_nif(elements_map, station, instant_term, options) do
      {:ok, %LookAngle{azimuth: azimuth, elevation: elevation, range_km: range_km}}
    end
  end

  @doc """
  Compute the topocentric look angle at a full-precision instant under an
  explicit UT1 validity mode (`:strict` default, or `:permissive`).

  Returns `{:ok, %{look_angle: %Sidereon.LookAngle{}, degraded: reason}}`.
  """
  @spec look_angle_at_instant_with_validity(Elements.t(), instant_input(), ground_station(), keyword()) ::
          {:ok, %{look_angle: LookAngle.t(), degraded: degrade_reason()}} | {:error, term()}
  def look_angle_at_instant_with_validity(tle, instant, ground_station, opts \\ []) do
    with {:ok, %Elements{} = tle} <- validate_tle(tle),
         {:ok, instant_term} <- Terms.gnss_instant(instant, &{:invalid_field, :instant, &1}),
         {:ok, station} <- validate_ground_station_finite(ground_station),
         {:ok, options} <- validate_look_angle_instant_options(opts, true),
         {:ok, elements_map} <- SGP4.to_nif_elements_map(tle),
         {:ok, {{azimuth, elevation, range_km}, degraded}} <-
           look_angle_at_instant_nif(elements_map, station, instant_term, options) do
      {:ok,
       %{
         look_angle: %LookAngle{azimuth: azimuth, elevation: elevation, range_km: range_km},
         degraded: degraded
       }}
    end
  end

  @doc """
  Compute topocentric look angles for one satellite over a list of
  full-precision instants.

  Options match `look_angle_at_instant/4`. Uses strict UT1 table coverage; call
  `look_angle_arc_at_instants_with_validity/4` to pass `:validity`.
  """
  @spec look_angle_arc_at_instants(Elements.t(), [instant_input()], ground_station(), keyword()) ::
          {:ok, [LookAngle.t()]} | {:error, term()}
  def look_angle_arc_at_instants(tle, instants, ground_station, opts \\ []) do
    with {:ok, %Elements{} = tle} <- validate_tle(tle),
         {:ok, instant_terms} <- validate_instants(instants),
         {:ok, station} <- validate_ground_station_finite(ground_station),
         {:ok, options} <- validate_look_angle_instant_options(opts, false),
         {:ok, elements_map} <- SGP4.to_nif_elements_map(tle),
         {:ok, {looks, _degraded}} <-
           look_angle_arc_at_instants_nif(elements_map, station, instant_terms, options) do
      {:ok,
       Enum.map(looks, fn {azimuth, elevation, range_km} ->
         %LookAngle{azimuth: azimuth, elevation: elevation, range_km: range_km}
       end)}
    end
  end

  @doc """
  Compute topocentric look angles for one satellite over a list of
  full-precision instants under an explicit UT1 validity mode.

  Returns `{:ok, %{look_angles: [%Sidereon.LookAngle{}], degraded: reason}}`.
  """
  @spec look_angle_arc_at_instants_with_validity(Elements.t(), [instant_input()], ground_station(), keyword()) ::
          {:ok, %{look_angles: [LookAngle.t()], degraded: degrade_reason()}} | {:error, term()}
  def look_angle_arc_at_instants_with_validity(tle, instants, ground_station, opts \\ []) do
    with {:ok, %Elements{} = tle} <- validate_tle(tle),
         {:ok, instant_terms} <- validate_instants(instants),
         {:ok, station} <- validate_ground_station_finite(ground_station),
         {:ok, options} <- validate_look_angle_instant_options(opts, true),
         {:ok, elements_map} <- SGP4.to_nif_elements_map(tle),
         {:ok, {looks, degraded}} <-
           look_angle_arc_at_instants_nif(elements_map, station, instant_terms, options) do
      {:ok,
       %{
         look_angles:
           Enum.map(looks, fn {azimuth, elevation, range_km} ->
             %LookAngle{azimuth: azimuth, elevation: elevation, range_km: range_km}
           end),
         degraded: degraded
       }}
    end
  end

  defp validate_tle(%Elements{} = tle), do: {:ok, tle}
  defp validate_tle(value), do: {:error, {:invalid_field, :tle, value}}

  defp validate_datetime(%DateTime{} = datetime, _field), do: {:ok, datetime}
  defp validate_datetime(value, field), do: {:error, {:invalid_field, field, value}}

  defp validate_ground_station(%{} = station) do
    with {:ok, latitude} <- required_number(station, :latitude),
         {:ok, longitude} <- required_number(station, :longitude),
         {:ok, altitude_m} <- required_number(station, :altitude_m) do
      {:ok, %{latitude: latitude, longitude: longitude, altitude_m: altitude_m}}
    end
  end

  defp validate_ground_station(value), do: {:error, {:invalid_field, :ground_station, value}}

  defp required_number(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} when is_number(value) -> {:ok, value}
      {:ok, value} -> {:error, {:invalid_field, key, value}}
      :error -> {:error, {:missing_field, key}}
    end
  end

  defp validate_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      with :ok <- validate_option_keys(opts),
           {:ok, min_elevation} <- optional_number(opts, :min_elevation, 0.0),
           {:ok, elevation_mask_deg} <- optional_finite_number(opts, :elevation_mask_deg, 0.0),
           {:ok, step_seconds} <- optional_positive_integer(opts, :step_seconds, 4320),
           {:ok, time_tolerance_seconds} <- optional_finite_number(opts, :time_tolerance_seconds, 0.0),
           {:ok, opsmode} <- optional_opsmode(opts, :opsmode) do
        {:ok,
         %{
           min_elevation: min_elevation,
           elevation_mask_deg: elevation_mask_deg,
           step_seconds: step_seconds,
           time_tolerance_seconds: time_tolerance_seconds,
           opsmode: opsmode
         }}
      end
    else
      {:error, {:invalid_option, :opts}}
    end
  end

  defp validate_options(_opts), do: {:error, {:invalid_option, :opts}}

  defp validate_option_keys(opts) do
    case Enum.find(opts, fn {key, _value} -> key not in @allowed_options end) do
      nil -> :ok
      {key, _value} -> {:error, {:invalid_option, key}}
    end
  end

  defp optional_number(opts, key, default) do
    case Keyword.fetch(opts, key) do
      {:ok, value} when is_number(value) -> {:ok, value}
      {:ok, _value} -> {:error, {:invalid_option, key}}
      :error -> {:ok, default}
    end
  end

  defp optional_finite_number(opts, key, default) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> Numbers.finite_float(value, on_error: fn _ -> {:invalid_option, key} end)
      :error -> {:ok, default}
    end
  end

  defp optional_positive_integer(opts, key, default) do
    case Keyword.fetch(opts, key) do
      {:ok, value} when is_integer(value) and value > 0 -> {:ok, value}
      {:ok, _value} -> {:error, {:invalid_option, key}}
      :error -> {:ok, default}
    end
  end

  defp optional_opsmode(opts, key) do
    case SGP4.opsmode_option(opts) do
      value when value in @allowed_opsmodes -> {:ok, value}
      _value -> {:error, {:invalid_option, key}}
    end
  end

  defp predict_with_elements(elements_map, station, start_time, end_time, options) do
    NIF.predict_passes_with_options(
      elements_map,
      station.latitude,
      station.longitude,
      station.altitude_m,
      UtcDateTime.to_nif_tuple(start_time),
      UtcDateTime.to_nif_tuple(end_time),
      options.min_elevation,
      options.elevation_mask_deg,
      options.step_seconds,
      options.time_tolerance_seconds,
      options.opsmode
    )
    |> NativeResult.wrap_value()
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp decode_pass({rise_us, set_us, max_elevation, max_elevation_time_us}) do
    rise = DateTime.from_unix!(rise_us, :microsecond)
    set = DateTime.from_unix!(set_us, :microsecond)

    %Sidereon.Pass{
      rise: rise,
      set: set,
      max_elevation: max_elevation,
      max_elevation_time: DateTime.from_unix!(max_elevation_time_us, :microsecond),
      duration_seconds: (set_us - rise_us) / 1_000_000
    }
  end

  defp validate_ground_station_finite(%{} = station) when not is_struct(station) do
    with {:ok, latitude} <- required_finite_float(station, :latitude),
         {:ok, longitude} <- required_finite_float(station, :longitude),
         {:ok, altitude_m} <- required_finite_float(station, :altitude_m) do
      {:ok, %{latitude: latitude, longitude: longitude, altitude_m: altitude_m}}
    end
  end

  defp validate_ground_station_finite(value), do: {:error, {:invalid_field, :ground_station, value}}

  defp required_finite_float(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} ->
        Numbers.finite_float(value, on_error: fn _ -> {:invalid_field, key, value} end)

      :error ->
        {:error, {:missing_field, key}}
    end
  end

  defp validate_instants(instants) do
    with {:ok, list} <- Terms.list(instants, &{:invalid_field, :instants, &1}) do
      list
      |> Enum.reduce_while({:ok, []}, fn instant, {:ok, acc} ->
        case Terms.gnss_instant(instant, &{:invalid_field, :instants, &1}) do
          {:ok, encoded} -> {:cont, {:ok, [encoded | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, rev} -> {:ok, Enum.reverse(rev)}
        {:error, _} = err -> err
      end
    end
  end

  defp validate_exact_options(opts, allow_validity?) do
    allowed = if allow_validity?, do: @exact_pass_validity_options, else: @exact_pass_options
    unsupported = if allow_validity?, do: [], else: [:validity]

    with {:ok, opts} <-
           Options.validate(opts,
             allowed: allowed,
             unsupported: unsupported,
             conflicts: [{:step_seconds, :coarse_step_seconds}],
             on_error: &format_option_error/1
           ),
         {:ok, elevation_mask_deg} <-
           optional_finite_float_opt(opts, :elevation_mask_deg, 0.0),
         {:ok, min_elevation} <-
           optional_nullable_finite_float_opt(opts, :min_elevation),
         {:ok, coarse_step_seconds} <-
           optional_step_seconds_opt(opts),
         {:ok, time_tolerance_seconds} <-
           optional_finite_float_opt(opts, :time_tolerance_seconds, 0.0),
         {:ok, opsmode} <-
           Terms.member(SGP4.opsmode_option(opts), @allowed_opsmodes, fn v ->
             {:invalid_option, {:opsmode, v}}
           end),
         {:ok, validity} <-
           Terms.member(
             Keyword.get(opts, :validity, CoreDefaults.get(:time_tables, :validity)),
             @allowed_validity_modes,
             fn v ->
               {:invalid_option, {:validity, v}}
             end
           ) do
      {:ok,
       %{
         elevation_mask_deg: elevation_mask_deg,
         min_elevation: min_elevation,
         coarse_step_seconds: coarse_step_seconds,
         time_tolerance_seconds: time_tolerance_seconds,
         opsmode: opsmode,
         validity: validity
       }}
    end
  end

  defp validate_look_angle_instant_options(opts, allow_validity?) do
    allowed =
      if allow_validity?,
        do: @look_angle_instant_validity_options,
        else: @look_angle_instant_options

    unsupported = if allow_validity?, do: [], else: [:validity]

    with {:ok, opts} <-
           Options.validate(opts,
             allowed: allowed,
             unsupported: unsupported,
             on_error: &format_option_error/1
           ),
         {:ok, opsmode} <-
           Terms.member(SGP4.opsmode_option(opts), @allowed_opsmodes, fn v ->
             {:invalid_option, {:opsmode, v}}
           end),
         {:ok, validity} <-
           Terms.member(
             Keyword.get(opts, :validity, CoreDefaults.get(:time_tables, :validity)),
             @allowed_validity_modes,
             fn v ->
               {:invalid_option, {:validity, v}}
             end
           ) do
      {:ok, %{opsmode: opsmode, validity: validity}}
    end
  end

  defp optional_finite_float_opt(opts, key, default) do
    case Keyword.fetch(opts, key) do
      {:ok, value} ->
        Numbers.finite_float(value, on_error: fn _ -> {:invalid_option, {key, value}} end)

      :error ->
        {:ok, default}
    end
  end

  defp optional_nullable_finite_float_opt(opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, value} ->
        Numbers.finite_float(value, on_error: fn _ -> {:invalid_option, {key, value}} end)

      :error ->
        {:ok, nil}
    end
  end

  defp optional_step_seconds_opt(opts) do
    cond do
      opts[:coarse_step_seconds] != nil ->
        optional_finite_float_opt(opts, :coarse_step_seconds, 4320.0)

      opts[:step_seconds] != nil ->
        optional_finite_float_opt(opts, :step_seconds, 4320.0)

      true ->
        {:ok, 4320.0}
    end
  end

  defp format_option_error(:not_keyword), do: {:invalid_option, :opts}
  defp format_option_error({:wrong_struct, mod}), do: {:invalid_option, {:wrong_struct, mod}}
  defp format_option_error({:unsupported, key}), do: {:invalid_option, {:unsupported, key}}
  defp format_option_error({:unknown, key}), do: {:invalid_option, key}
  defp format_option_error({:conflict, a, b}), do: {:invalid_option, {:conflict, a, b}}
  defp format_option_error({:contradicts_data, key, reason}), do: {:invalid_option, {key, reason}}

  defp predict_exact_with_elements(elements_map, station, start_tuple, end_tuple, options) do
    NIF.predict_exact_passes(
      elements_map,
      station.latitude,
      station.longitude,
      station.altitude_m,
      start_tuple,
      end_tuple,
      options.elevation_mask_deg,
      options.min_elevation,
      options.coarse_step_seconds,
      options.time_tolerance_seconds,
      options.opsmode,
      options.validity
    )
    |> unwrap_nif_result()
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp pass_instant_to_utc_epoch_nif(instant_term) do
    NIF.pass_instant_to_utc_epoch(instant_term)
    |> unwrap_nif_result()
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp look_angle_at_instant_nif(elements_map, station, instant_term, options) do
    NIF.look_angle_at_instant_nif(
      elements_map,
      station.latitude,
      station.longitude,
      station.altitude_m,
      instant_term,
      options.opsmode,
      options.validity
    )
    |> unwrap_nif_result()
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp look_angle_arc_at_instants_nif(elements_map, station, instant_terms, options) do
    NIF.look_angle_arc_at_instants_nif(
      elements_map,
      station.latitude,
      station.longitude,
      station.altitude_m,
      instant_terms,
      options.opsmode,
      options.validity
    )
    |> unwrap_nif_result()
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp unwrap_nif_result({:ok, value}), do: {:ok, value}
  defp unwrap_nif_result({:error, _} = err), do: err
  defp unwrap_nif_result(value), do: NativeResult.wrap_value(value)
end

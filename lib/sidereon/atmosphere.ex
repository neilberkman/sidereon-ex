defmodule Sidereon.Atmosphere do
  @moduledoc """
  Atmospheric density via the NRLMSISE-00 empirical model.

  NRLMSISE-00 computes total mass density and temperature from the surface
  to the lower exosphere (~1000 km). It is the standard model used for
  satellite drag prediction.

  The reported `density` is the drag-effective total mass density (`gtd7d`):
  anomalous oxygen is folded in, which matters above ~500 km. This is the
  correct quantity for drag users.

  ## Valid domain

  - `altitude_km` must be in `[0, 1000]` km (returns
    `{:error, {:invalid_field, :altitude_km, value}}` outside this range).
  - `latitude` must be in `[-90, 90]` degrees (refused by the engine with
    `{:error, {:nif_error, :out_of_domain}}` outside this range).
  - Day of year must be in `1..=366` (enforced from the calendar date; invalid
    dates return `{:error, {:invalid_datetime, datetime}}`).
  - `:f107`, `:f107a`, and `:ap` must be finite and non-negative (negative or
    non-numeric values return `{:error, {:invalid_option, key}}`).
  - `:ap_array`, when supplied and non-`nil`, must be a seven-element list of
    finite non-negative numbers (or a `Sidereon.SpaceWeather.ApHistory` struct
    whose `:ap` field holds seven finite non-negative numbers) in NRLMSISE-00
    `ApArray` order:
    1. daily Ap index,
    2. 3-hour Ap for the evaluation time,
    3. 3-hour Ap 3 hours prior,
    4. 3-hour Ap 6 hours prior,
    5. 3-hour Ap 9 hours prior,
    6. average of eight 3-hour Ap indices from 12 to 33 hours prior,
    7. average of eight 3-hour Ap indices from 36 to 57 hours prior.
    A wrong count, negative value, non-finite value, or unsupported shape
    returns `{:error, {:invalid_option, :ap_array}}`.
  - Every finite result of the model is returned, a negative density included. An
    evaluation whose result is not finite returns
    `{:error, {:nif_error, :out_of_domain}}`.
  - Without `:ap_array` (or with `ap_array: nil`), `density/3` evaluates
    daily-`Ap` mode (`gtd7d` with `Flags::metric()`). With `:ap_array`, it
    evaluates 3-hour magnetic-history mode (`gtd7d` with `Flags::metric()` and
    `switches[9] = -1`), computing local solar time from UT seconds and
    longitude identically to daily-`Ap` mode.

  ## Quick example

      position = %{latitude: 0.0, longitude: 0.0, altitude_km: 400.0}
      indices = [f107: 180.0, f107a: 160.0, ap: 15.0]
      {:ok, result} = Sidereon.Atmosphere.density(position, ~U[2024-06-20 12:00:00Z], indices)
      result.density     # kg/m^3 (e.g., ~3e-12 at ISS altitude)
      result.temperature # K

  ## Solar/geomagnetic indices

  The model depends on space weather conditions. `:f107`, `:f107a` and `:ap` are
  required, and `:ap_array` is optional: between quiet and active days the density at
  400 km differs several times over. `moderate_indices/0` gives the values of
  a moderate day for an estimate without a date.

  Values returned by `Sidereon.SpaceWeather.ap_array_at/2` or
  `Sidereon.SpaceWeather.ap_history_at_with_policy/3` can be passed directly as
  `:ap_array`:

      {:ok, sw} = Sidereon.SpaceWeather.space_weather_at(table, epoch_j2000_s)
      {:ok, ap_array} = Sidereon.SpaceWeather.ap_array_at(table, epoch_j2000_s)
      {:ok, result} =
        Sidereon.Atmosphere.density(position, datetime,
          f107: sw.f107,
          f107a: sw.f107a,
          ap: sw.ap,
          ap_array: ap_array
        )

  For operational use, fetch current indices from NOAA/SWPC or CelesTrak.
  """

  alias Sidereon.CoreDefaults
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.SpaceWeather.ApHistory
  alias Sidereon.UtcDateTime
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.OptionKeys
  alias Sidereon.Validation.Terms

  @allowed_options [:f107, :f107a, :ap, :ap_array]
  @model_options [:local_solar_time_h, :switches, :anomalous_oxygen]
  @max_altitude_km 1000.0

  @type position :: %{
          latitude: number(),
          longitude: number(),
          altitude_km: number()
        }
  @type datetime ::
          DateTime.t()
          | {{integer(), integer(), integer()}, {integer(), integer(), number()}}
  @typedoc """
  Seven-element NRLMSISE-00 geomagnetic Ap history in engine `ApArray` order,
  or a `Sidereon.SpaceWeather.ApHistory` struct.
  """
  @type ap_array :: [number()] | ApHistory.t()
  @type option ::
          {:f107, number()}
          | {:f107a, number()}
          | {:ap, number()}
          | {:ap_array, ap_array() | nil}
  @type result :: %{density: float(), temperature: float()}
  @type density_error ::
          {:missing_field, atom()}
          | {:invalid_field, atom(), term()}
          | {:invalid_option, atom()}
          | {:invalid_datetime, term()}
          | {:nif_error, term()}

  @doc """
  The space weather indices of a moderate day: F10.7 and F10.7A of 150 and an Ap of 4.

  They are no forecast and no mean of a date. State them where an estimate of the
  density is enough.
  """
  @spec moderate_indices() :: [option()]
  def moderate_indices, do: for(key <- [:f107, :f107a, :ap], do: {key, CoreDefaults.get(:space_weather, key)})

  @doc """
  Compute atmospheric density and temperature at a given position and time.

  ## Parameters

    - `position` - geodetic position as `%{latitude: deg, longitude: deg, altitude_km: km}`,
      with `latitude` in `[-90, 90]` degrees and `altitude_km` in `[0, 1000]` km
    - `datetime` - observation time as `DateTime` or `{{y,m,d},{h,m,s}}` tuple
      (calendar date with day of year in `1..=366`)
    - `opts` - keyword list of non-negative finite space weather indices. One of the
      first three that is missing returns `{:error, {:missing_field, key}}`:
      - `:f107` - daily 10.7 cm solar radio flux, required
      - `:f107a` - 81-day average of F10.7, required
      - `:ap` - daily geomagnetic Ap index, required
      - `:ap_array` - optional 7-element 3-hour geomagnetic Ap history list (as
        returned by `Sidereon.SpaceWeather.ap_array_at/2`) or
        `Sidereon.SpaceWeather.ApHistory` struct (as returned by
        `Sidereon.SpaceWeather.ap_history_at_with_policy/3`), in `ApArray`
        order: `[daily_ap, ap_0h, ap_m3h, ap_m6h, ap_m9h, ap_avg_12_33h, ap_avg_36_57h]`.
        When given and non-`nil`, evaluates `gtd7d` with `Flags::metric()` and
        `switches[9] = -1` using the 3-hour magnetic history instead of scalar
        `:ap`.

  ## Returns

  `{:ok, %{density: kg_per_m3, temperature: kelvin}}` or `{:error, reason}`.
  A latitude outside `[-90, 90]` degrees and an evaluation with a result that is not
  finite return `{:error, {:nif_error, :out_of_domain}}`.

  ## Examples

      # ISS altitude with moderate solar activity
      pos = %{latitude: 28.5, longitude: -80.6, altitude_km: 408.0}
      moderate = Sidereon.Atmosphere.moderate_indices()
      {:ok, result} = Sidereon.Atmosphere.density(pos, ~U[2024-06-20 12:00:00Z], moderate)

      # With explicit solar indices
      {:ok, result} = Sidereon.Atmosphere.density(pos, ~U[2024-06-20 12:00:00Z],
        f107: 180.0, f107a: 160.0, ap: 15.0)

      # With 3-hour geomagnetic Ap history
      ap_history = [16.0, 17.0, 16.0, 15.0, 14.0, 9.5, 4.125]
      {:ok, result} = Sidereon.Atmosphere.density(pos, ~U[2024-06-20 12:00:00Z],
        f107: 180.0, f107a: 160.0, ap: 16.0, ap_array: ap_history)
  """
  @spec density(term(), term(), [option()] | keyword()) :: {:ok, result()} | {:error, density_error()}
  def density(position, datetime, opts) do
    with {:ok, %{latitude: lat, longitude: lon, altitude_km: alt}} <- validate_position(position),
         {:ok, %{year: year, doy: doy, seconds_of_day: seconds_of_day}} <-
           datetime_fields(datetime),
         {:ok, %{f107: f107, f107a: f107a, ap: ap, ap_array: ap_array}} <- validate_options(opts) do
      call_nif(lat, lon, alt, year, doy, seconds_of_day, f107, f107a, ap, ap_array)
    end
  end

  @typedoc "Options of `nrlmsise00/3` beside those of `density/3`."
  @type nrlmsise00_option ::
          option()
          | {:local_solar_time_h, number()}
          | {:switches, [integer()]}
          | {:anomalous_oxygen, boolean()}

  @typedoc """
  The number densities of the species in 1/m³, the total mass density in kg/m³ and the
  temperatures in K.
  """
  @type composition :: %{
          helium: float(),
          atomic_oxygen: float(),
          molecular_nitrogen: float(),
          molecular_oxygen: float(),
          argon: float(),
          hydrogen: float(),
          atomic_nitrogen: float(),
          anomalous_oxygen: float(),
          density: float(),
          temperature: float(),
          exospheric_temperature: float()
        }

  @doc """
  Evaluate NRLMSISE-00 with every species and both temperatures.

  Takes the arguments and options of `density/3`, and

    * `:local_solar_time_h` - the local apparent solar time in hours. Without it the time
      follows from the second of the day and the longitude, see `local_solar_time/2`.
    * `:switches` - the 24 variation switches of the model in place of
      `default_switches/0`. The first one selects metric units; with 0 the densities are
      in 1/cm³ and g/cm³. Switch 9 (the first is number 0) reads the 3-hour Ap history
      with -1, so it goes together with `:ap_array`: one of the two without the other
      returns `{:error, {:option_requires, :switches, :ap_array}}` or
      `{:error, {:incompatible_options, [:switches, :ap_array]}}`. Without `:switches`,
      `:ap_array` sets switch 9 itself.
    * `:anomalous_oxygen` - whether the total density contains the anomalous oxygen, as
      drag needs it and `density/3` returns it (default: `true`). The number density of the
      anomalous oxygen is returned either way.

  Returns `{:ok, composition}` or `{:error, reason}` as `density/3` does.
  """
  @spec nrlmsise00(term(), term(), [nrlmsise00_option()]) :: {:ok, composition()} | {:error, term()}
  def nrlmsise00(position, datetime, opts) do
    with {:ok, place} <- validate_position(position),
         {:ok, time} <- datetime_fields(datetime),
         {:ok, indices} <- validate_options(opts, @allowed_options ++ @model_options),
         {:ok, solar_time} <- solar_time_option(opts),
         {:ok, switches} <- switches_option(opts, indices.ap_array),
         {:ok, anomalous} <-
           Terms.boolean(Keyword.get(opts, :anomalous_oxygen, true), fn _ -> {:invalid_option, :anomalous_oxygen} end) do
      place
      |> Map.merge(time)
      |> Map.merge(indices)
      |> Map.merge(%{local_solar_time_h: solar_time, switches: switches, anomalous_oxygen: anomalous})
      |> evaluate()
    end
  end

  @doc "The 24 variation switches that `density/3` evaluates the model with, without an Ap history."
  @spec default_switches() :: [integer()]
  def default_switches, do: NIF.atmosphere_metric_switches()

  @doc "The local solar time in hours at a second of the UTC day and an east longitude in degrees."
  @spec local_solar_time(number(), number()) :: {:ok, float()} | {:error, {:invalid_field, atom(), term()}}
  def local_solar_time(seconds_of_day, longitude) do
    with {:ok, seconds} <-
           Numbers.finite_float(seconds_of_day,
             on_error: fn _ -> {:invalid_field, :seconds_of_day, seconds_of_day} end
           ),
         {:ok, degrees} <-
           Numbers.finite_float(longitude, on_error: fn _ -> {:invalid_field, :longitude, longitude} end),
         do: {:ok, NIF.atmosphere_local_solar_time(seconds, degrees)}
  end

  defp evaluate(input) do
    case NIF.atmosphere_nrlmsise00(input) do
      {[he, o, n2, o2, ar, density, h, n, anomalous], {exospheric, temperature}} ->
        {:ok,
         %{
           helium: he,
           atomic_oxygen: o,
           molecular_nitrogen: n2,
           molecular_oxygen: o2,
           argon: ar,
           hydrogen: h,
           atomic_nitrogen: n,
           anomalous_oxygen: anomalous,
           density: density,
           temperature: temperature,
           exospheric_temperature: exospheric
         }}

      {:error, reason} ->
        {:error, {:nif_error, reason}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :atmosphere_nrlmsise00, :nif_error)
  end

  defp solar_time_option(opts) do
    case Keyword.get(opts, :local_solar_time_h) do
      nil -> {:ok, nil}
      value -> Numbers.finite_float(value, on_error: fn _ -> {:invalid_option, :local_solar_time_h} end)
    end
  end

  defp switches_option(opts, ap_array) do
    case {Keyword.get(opts, :switches), ap_array} do
      {nil, nil} -> {:ok, default_switches()}
      {nil, _history} -> {:ok, List.replace_at(default_switches(), 9, -1)}
      {switches, _history} -> stated_switches(switches, ap_array)
    end
  end

  defp stated_switches(switches, ap_array) do
    if is_list(switches) and not List.improper?(switches) and length(switches) == 24 and
         Enum.all?(switches, &match?({:ok, _}, Numbers.integer(&1, :i32))) do
      reads_history = Enum.at(switches, 9) < 0 and rem(Enum.at(switches, 9), 2) != 0

      cond do
        reads_history and ap_array == nil -> {:error, {:option_requires, :switches, :ap_array}}
        not reads_history and ap_array != nil -> {:error, {:incompatible_options, [:switches, :ap_array]}}
        true -> {:ok, switches}
      end
    else
      {:error, {:invalid_option, :switches}}
    end
  end

  defp call_nif(lat, lon, alt, year, doy, sec, f107, f107a, ap, nil) do
    case Sidereon.NIF.atmosphere_density(
           lat * 1.0,
           lon * 1.0,
           alt * 1.0,
           year,
           doy,
           sec * 1.0,
           f107 * 1.0,
           f107a * 1.0,
           ap * 1.0
         ) do
      {:error, reason} ->
        {:error, {:nif_error, reason}}

      {density, temperature} when is_float(density) and is_float(temperature) ->
        {:ok, %{density: density, temperature: temperature}}
    end
  rescue
    e in ErlangError -> Sidereon.NifCall.error(e, __STACKTRACE__, :atmosphere_density, :nif_error)
  end

  defp call_nif(lat, lon, alt, year, doy, sec, f107, f107a, ap, ap_array) do
    case Sidereon.NIF.atmosphere_density_with_ap_array(
           lat * 1.0,
           lon * 1.0,
           alt * 1.0,
           year,
           doy,
           sec * 1.0,
           f107 * 1.0,
           f107a * 1.0,
           ap * 1.0,
           ap_array
         ) do
      {:error, reason} ->
        {:error, {:nif_error, reason}}

      {density, temperature} when is_float(density) and is_float(temperature) ->
        {:ok, %{density: density, temperature: temperature}}
    end
  rescue
    e in ErlangError ->
      Sidereon.NifCall.error(e, __STACKTRACE__, :atmosphere_density_with_ap_array, :nif_error)
  end

  defp validate_position(%{} = position) do
    with {:ok, latitude} <- required_number(position, :latitude),
         {:ok, longitude} <- required_number(position, :longitude),
         {:ok, altitude_km} <- required_number(position, :altitude_km),
         :ok <- validate_altitude(altitude_km, Map.fetch!(position, :altitude_km)) do
      {:ok, %{latitude: latitude, longitude: longitude, altitude_km: altitude_km}}
    end
  end

  defp validate_position(value), do: {:error, {:invalid_field, :position, value}}

  defp validate_altitude(alt, _raw) when alt >= 0.0 and alt <= @max_altitude_km, do: :ok
  defp validate_altitude(_alt, raw), do: {:error, {:invalid_field, :altitude_km, raw}}

  defp required_number(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} ->
        case Numbers.finite_float(value, on_error: fn _ -> {:invalid_field, key, value} end) do
          {:ok, float_value} -> {:ok, float_value}
          {:error, _} = err -> err
        end

      :error ->
        {:error, {:missing_field, key}}
    end
  end

  defp datetime_fields(%DateTime{} = dt) do
    {{year, month, day}, {hour, minute, second, microsecond}} = UtcDateTime.to_nif_tuple(dt)

    {:ok,
     %{
       year: year,
       doy: Date.day_of_year(Date.new!(year, month, day)),
       seconds_of_day: Sidereon.NIF.civil_second_of_day(hour, minute, second / 1.0) + microsecond / 1_000_000
     }}
  end

  defp datetime_fields({{year, month, day}, {hour, minute, second}} = datetime)
       when is_integer(year) and is_integer(month) and is_integer(day) and is_integer(hour) and is_integer(minute) and
              is_number(second) do
    with {:ok, date} <- Date.new(year, month, day),
         true <- valid_time?(hour, minute, second) do
      {:ok,
       %{
         year: year,
         doy: Date.day_of_year(date),
         seconds_of_day: Sidereon.NIF.civil_second_of_day(hour, minute, second / 1.0)
       }}
    else
      _ -> {:error, {:invalid_datetime, datetime}}
    end
  end

  defp datetime_fields(datetime), do: {:error, {:invalid_datetime, datetime}}

  defp valid_time?(hour, minute, second) do
    hour in 0..23 and minute in 0..59 and second >= 0 and second < 60
  end

  defp validate_options(opts, allowed \\ @allowed_options)

  defp validate_options(opts, allowed) when is_list(opts) do
    if Keyword.keyword?(opts) do
      with {:ok, opts} <- stated_options(opts, allowed),
           {:ok, f107} <- required_index(opts, :f107),
           {:ok, f107a} <- required_index(opts, :f107a),
           {:ok, ap} <- required_index(opts, :ap),
           {:ok, ap_array} <- optional_ap_array(opts) do
        {:ok, %{f107: f107, f107a: f107a, ap: ap, ap_array: ap_array}}
      end
    else
      {:error, {:invalid_option, :opts}}
    end
  end

  defp validate_options(_opts, _allowed), do: {:error, {:invalid_option, :opts}}

  defp stated_options(opts, allowed) do
    with {:unknown, key} <- OptionKeys.only(opts, allowed), do: {:error, {:invalid_option, key}}
  end

  defp required_index(opts, key) do
    with {:ok, value} <- Keyword.fetch(opts, key),
         {:ok, index} when index >= 0.0 <- Numbers.finite_float(value, on_error: fn _ -> :invalid end) do
      {:ok, index}
    else
      :error -> {:error, {:missing_field, key}}
      _invalid -> {:error, {:invalid_option, key}}
    end
  end

  defp optional_ap_array(opts) do
    case Keyword.fetch(opts, :ap_array) do
      :error -> {:ok, nil}
      {:ok, %ApHistory{ap: values}} -> validate_ap_array(values)
      {:ok, values} -> validate_ap_array(values)
    end
  end

  defp validate_ap_array(values) when is_list(values) do
    if not List.improper?(values) and length(values) == 7 do
      case Numbers.finite_float_list(values, on_error: fn _ -> {:invalid_option, :ap_array} end) do
        {:ok, floats} ->
          if Enum.all?(floats, &(&1 >= 0.0)) do
            {:ok, floats}
          else
            {:error, {:invalid_option, :ap_array}}
          end

        {:error, _} = err ->
          err
      end
    else
      {:error, {:invalid_option, :ap_array}}
    end
  end

  defp validate_ap_array(_other), do: {:error, {:invalid_option, :ap_array}}
end

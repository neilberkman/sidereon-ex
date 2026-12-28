defmodule Sidereon.Constellation do
  @moduledoc """
  Manage and propagate satellite constellations.

  Build a constellation from parsed TLEs and propagate all satellites to a
  given time. Useful for visibility computations over a shared fleet.

  ## Examples

      constellation = Sidereon.Constellation.from_tles("custom", tles)
      constellation.count

      # Propagate all satellites to now
      positions = Sidereon.Constellation.propagate_all(constellation, DateTime.utc_now())
      Enum.each(positions, fn {norad_id, pos} ->
        IO.puts("\#{norad_id}: \#{inspect(pos)}")
      end)

      # Find visible satellites from a ground station
      {:ok, visible} = Sidereon.Constellation.visible_from(constellation, station, datetime)
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.Elements
  alias Sidereon.ExactPass
  alias Sidereon.Geodetic
  alias Sidereon.LookAngle
  alias Sidereon.NIF
  alias Sidereon.Pass
  alias Sidereon.SGP4
  alias Sidereon.UtcDateTime
  alias Sidereon.Validation.{NativeResult, Numbers, Options, Terms}

  @passes_keys [:elevation_mask_deg, :min_elevation, :opsmode, :step_seconds, :time_tolerance_seconds]

  defstruct [:name, :satellites, :count]

  @type t :: %__MODULE__{
          name: String.t(),
          satellites: [Elements.t()],
          count: non_neg_integer()
        }

  @type visible_satellite :: %{
          catalog_number: String.t() | nil,
          elevation: float(),
          azimuth: float(),
          range_km: float(),
          position: {float(), float(), float()}
        }

  @type invalid_satellites :: [{String.t() | nil, {:error, term()}}]

  @type visible_error ::
          {:invalid_satellites, invalid_satellites()}
          | {:satellite, non_neg_integer(), detailed_pass_error()}
          | detailed_pass_error()
          | {:nif_error, String.t()}
          | {:invalid_option, atom()}

  @type fleet_pass :: %{
          satellite_index: non_neg_integer(),
          catalog_number: String.t() | nil,
          pass: Pass.t()
        }

  @type batch_error ::
          {:invalid_satellites, invalid_satellites()}
          | {:invalid_option, term()}
          | {:invalid_field, atom(), term()}
          | :invalid_input
          | {:nif_error, String.t()}
          | {:invalid_option, atom()}

  @type detailed_look_arc :: %{
          satellite_index: non_neg_integer(),
          value: [LookAngle.t()] | nil,
          error: Sidereon.Coverage.look_angle_error() | nil
        }

  @type detailed_ground_track :: %{
          satellite_index: non_neg_integer(),
          value: [Geodetic.t()] | nil,
          error: Sidereon.Coverage.look_angle_error() | nil
        }

  @type detailed_pass_error ::
          {:satellite_initialization, Sidereon.Coverage.sgp4_error()}
          | {:sgp4, integer()}
          | {:invalid_input, String.t() | atom(), String.t()}
          | {:ut1_outside_coverage, :before_coverage | :after_coverage}

  @type detailed_fleet_pass :: %{
          satellite_index: non_neg_integer(),
          value: %{catalog_number: String.t() | nil, passes: [Pass.t()]} | nil,
          error: detailed_pass_error() | nil
        }

  @type detailed_visible_satellite :: %{
          satellite_index: non_neg_integer(),
          value: visible_satellite() | nil,
          degraded: :before_coverage | :after_coverage | nil,
          error: detailed_pass_error() | nil
        }

  @type fleet_exact_pass :: %{
          satellite_index: non_neg_integer(),
          catalog_number: String.t() | nil,
          pass: ExactPass.t()
        }

  @type detailed_fleet_exact_pass :: %{
          satellite_index: non_neg_integer(),
          value:
            %{
              catalog_number: String.t() | nil,
              passes: [ExactPass.t()],
              degraded: :before_coverage | :after_coverage | nil
            }
            | nil,
          error: detailed_pass_error() | nil
        }

  @type detailed_look_arc_at_instants :: %{
          satellite_index: non_neg_integer(),
          value: [LookAngle.t()] | nil,
          degraded: :before_coverage | :after_coverage | nil,
          error: Sidereon.Coverage.look_angle_error() | nil
        }

  @doc """
  Create a constellation from a list of TLEs.

  ## Examples

      constellation = Sidereon.Constellation.from_tles("custom", tles)
  """
  @spec from_tles(String.t(), [Elements.t()]) :: t()
  def from_tles(name, tles) do
    %__MODULE__{
      name: name,
      satellites: tles,
      count: length(tles)
    }
  end

  @doc """
  Propagate all satellites to a given time.

  Returns a list of `{catalog_number, {:ok, teme_state}}` or
  `{catalog_number, {:error, reason}}` tuples.

  ## Examples

      results = Sidereon.Constellation.propagate_all(constellation, ~U[2024-07-04 00:00:00Z])
      for {id, {:ok, teme}} <- results do
        IO.puts("\#{id}: \#{inspect(teme.position)}")
      end
  """
  @spec propagate_all(t(), DateTime.t()) :: [
          {String.t() | nil, {:ok, Sidereon.TemeState.t()} | {:error, term()}}
        ]
  def propagate_all(%__MODULE__{satellites: sats}, datetime) do
    sat_refs = Enum.map(sats, &{satellite_catalog_number(&1), &1})
    previous_trap_exit = Process.flag(:trap_exit, true)

    try do
      sat_refs
      |> Task.async_stream(
        fn {catalog_number, tle} ->
          {catalog_number, SGP4.propagate(tle, datetime)}
        end,
        max_concurrency: System.schedulers_online() * 2,
        timeout: 5_000
      )
      |> Enum.zip(sat_refs)
      |> Enum.map(fn
        {{:ok, result}, _sat_ref} ->
          result

        {{:exit, reason}, {catalog_number, _tle}} ->
          {catalog_number, {:error, {:task_exit, reason}}}
      end)
    after
      Process.flag(:trap_exit, previous_trap_exit)
    end
  end

  @doc """
  Find satellites visible from a ground station at a given time.

  Returns satellites at or above `:min_elevation` degrees, sorted by elevation
  (highest first). A satellite without a position at that time, such as one whose
  elements SGP4 refuses or one that decayed, is the error of the call,
  `{:error, {:satellite, satellite_index, reason}}`, named as in `passes/5` if several
  fail. `visible_from_detailed/4` keeps the other satellites.

  ## Options

    * `:min_elevation` - minimum elevation in degrees (default: 0.0)
    * `:opsmode` - SGP4 operation mode, `:improved` (default) or `:afspc`. Each
      satellite is built with this opsmode, so visibility is consistent with the
      look angle and passes computed under the same opsmode.

  ## Examples

      {:ok, visible} = Sidereon.Constellation.visible_from(constellation, station, datetime)
      for sat <- visible do
        IO.puts("\#{sat.catalog_number}: el=\#{sat.elevation}° range=\#{sat.range_km} km")
      end
  """
  @spec visible_from(t(), map(), DateTime.t(), keyword()) ::
          {:ok, [visible_satellite()]} | {:error, visible_error()}
  @option_keys [:min_elevation, :opsmode]
  def visible_from(%__MODULE__{} = constellation, station, datetime, opts \\ []) do
    with {:ok, {outcomes, _degraded}} <- visible_outcomes(constellation, station, datetime, opts) do
      # Refused elements come before a satellite that decayed, as in `passes/5`.
      failed = for {{:error, reason}, index} <- Enum.with_index(outcomes), do: {:satellite, index, reason}
      decayed? = &match?({:satellite, _index, {:sgp4, _code}}, &1)

      case Enum.reject(failed, decayed?) ++ failed do
        [] ->
          visible = for {:ok, row} when row != nil <- outcomes, do: decode_visible(row)
          {:ok, Enum.sort_by(visible, & &1.elevation, :desc)}

        [first | _] ->
          {:error, first}
      end
    end
  end

  @doc """
  Tell for every satellite whether it is visible from a ground station at a given time.

  Returns one map for each satellite, in the order of the constellation. `:value` holds
  the satellite as in `visible_from/4`, or `nil` for one below `:min_elevation`, and
  `:error` the reason why a satellite has no position at that time.

  Accepts the options of `visible_from/4` plus `:validity`: `:strict` (default) refuses
  an instant outside the UT1 table with
  `{:error, {:ut1_outside_coverage, :before_coverage | :after_coverage}}`, and
  `:permissive` uses the long-term UT1 there and states the side in `:degraded`.
  """
  @spec visible_from_detailed(t(), map(), DateTime.t(), keyword()) ::
          {:ok, [detailed_visible_satellite()]} | {:error, visible_error()}
  @option_keys [:min_elevation, :opsmode, :validity]
  def visible_from_detailed(%__MODULE__{} = constellation, station, datetime, opts \\ []) do
    with {:ok, {outcomes, degraded}} <- visible_outcomes(constellation, station, datetime, opts) do
      outcomes
      |> Enum.with_index(fn
        {:ok, row}, index ->
          %{satellite_index: index, value: row && decode_visible(row), degraded: degraded, error: nil}

        {:error, reason}, index ->
          %{satellite_index: index, value: nil, degraded: nil, error: reason}
      end)
      |> then(&{:ok, &1})
    end
  end

  @doc """
  Compute topocentric look-angle arcs from a ground station for every satellite
  over a shared epoch grid.

  Returns one arc per satellite in fleet order (the constellation's
  `satellites` order): element `i` is a list of `%Sidereon.LookAngle{}` for
  `satellites[i]`, one per datetime. A satellite whose element set fails SGP4
  initialization yields an empty arc, so the result stays index-aligned with the
  constellation. This is the batched companion to `Sidereon.look_angle/4`.

  ## Options

    * `:opsmode` - SGP4 operation mode, `:improved` (default) or `:afspc`. Each
      satellite is built with this opsmode, so the arcs are consistent with
      `visible_from/4` and `passes/5` computed under the same opsmode.

  ## Examples

      times = for s <- 0..600//60, do: DateTime.add(DateTime.utc_now(), s, :second)
      {:ok, arcs} = Sidereon.Constellation.look_angle_arcs(constellation, station, times)
      hd(arcs) |> hd() |> Map.get(:elevation)
  """
  @spec look_angle_arcs(t(), map(), [DateTime.t()], keyword()) ::
          {:ok, [[LookAngle.t()]]} | {:error, batch_error()}
  @option_keys [:opsmode]
  def look_angle_arcs(%__MODULE__{} = constellation, station, datetimes, opts \\ []) when is_list(datetimes) do
    with {:ok, opsmode} <- validate_opsmode(SGP4.opsmode_option(opts)),
         {:ok, datetimes} <- validate_datetimes(datetimes),
         {:ok, elements_maps} <- constellation_elements_maps(constellation),
         {:ok, arcs} <- look_angle_arcs_nif(elements_maps, station, datetimes, opsmode) do
      {:ok,
       Enum.map(arcs, fn arc ->
         Enum.map(arc, fn {azimuth, elevation, range_km} ->
           %LookAngle{azimuth: azimuth, elevation: elevation, range_km: range_km}
         end)
       end)}
    end
  end

  @doc """
  Compute typed, index-preserving look-angle outcomes for every satellite.

  Every input satellite receives one outcome; a successful empty arc has a nil
  error, while initialization, propagation, and frame errors retain their typed
  `t:Sidereon.Coverage.look_angle_error/0` value.
  """
  @spec look_angle_arcs_detailed(t(), map(), [DateTime.t()], keyword()) ::
          {:ok, [detailed_look_arc()]} | {:error, batch_error()}
  @option_keys [:opsmode]
  def look_angle_arcs_detailed(%__MODULE__{} = constellation, station, datetimes, opts \\ []) when is_list(datetimes) do
    with {:ok, opsmode} <- validate_opsmode(SGP4.opsmode_option(opts)),
         {:ok, datetimes} <- validate_datetimes(datetimes),
         {:ok, elements_maps} <- constellation_elements_maps(constellation),
         {:ok, outcomes} <-
           look_angle_arcs_detailed_nif(elements_maps, station, datetimes, opsmode) do
      {:ok,
       Enum.map(outcomes, fn
         {index, {:ok, looks}} ->
           %{
             satellite_index: index,
             value:
               Enum.map(looks, fn {azimuth, elevation, range_km} ->
                 %LookAngle{azimuth: azimuth, elevation: elevation, range_km: range_km}
               end),
             error: nil
           }

         {index, {:error, error}} ->
           %{satellite_index: index, value: nil, error: error}
       end)}
    end
  end

  @doc """
  Compute typed, index-preserving WGS84 ground-track outcomes for every satellite.
  """
  @spec ground_tracks_detailed(t(), [DateTime.t()], keyword()) ::
          {:ok, [detailed_ground_track()]} | {:error, batch_error()}
  @option_keys [:opsmode]
  def ground_tracks_detailed(%__MODULE__{} = constellation, datetimes, opts \\ []) when is_list(datetimes) do
    with {:ok, opsmode} <- validate_opsmode(SGP4.opsmode_option(opts)),
         {:ok, datetimes} <- validate_datetimes(datetimes),
         {:ok, elements_maps} <- constellation_elements_maps(constellation),
         {:ok, outcomes} <- ground_tracks_detailed_nif(elements_maps, datetimes, opsmode) do
      {:ok,
       Enum.map(outcomes, fn
         {index, {:ok, points}} ->
           %{
             satellite_index: index,
             value:
               Enum.map(points, fn {latitude, longitude, altitude_km} ->
                 %Geodetic{latitude: latitude, longitude: longitude, altitude_km: altitude_km}
               end),
             error: nil
           }

         {index, {:error, error}} ->
           %{satellite_index: index, value: nil, error: error}
       end)}
    end
  end

  @doc """
  Compute WGS84 sub-satellite ground tracks for every satellite over a shared
  epoch grid.

  Returns one track per satellite in fleet order: element `i` is a list of
  `%Sidereon.Geodetic{}` (latitude/longitude in degrees, ellipsoidal altitude in
  km) for `satellites[i]`, one per datetime. Each point is reduced
  TEME -> GCRS -> ITRS -> WGS84 geodetic by the engine's transforms. A satellite
  whose element set fails SGP4 initialization yields an empty track, keeping the
  result index-aligned. This is the batched companion to `Sidereon.ground_track/3`.

  ## Options

    * `:opsmode` - SGP4 operation mode, `:improved` (default) or `:afspc`.

  ## Examples

      times = for s <- 0..600//60, do: DateTime.add(DateTime.utc_now(), s, :second)
      {:ok, tracks} = Sidereon.Constellation.ground_tracks(constellation, times)
      hd(tracks) |> hd() |> Map.get(:latitude)
  """
  @spec ground_tracks(t(), [DateTime.t()], keyword()) ::
          {:ok, [[Geodetic.t()]]} | {:error, batch_error()}
  @option_keys [:opsmode]
  def ground_tracks(%__MODULE__{} = constellation, datetimes, opts \\ []) when is_list(datetimes) do
    with {:ok, opsmode} <- validate_opsmode(SGP4.opsmode_option(opts)),
         {:ok, datetimes} <- validate_datetimes(datetimes),
         {:ok, elements_maps} <- constellation_elements_maps(constellation),
         {:ok, tracks} <- ground_tracks_nif(elements_maps, datetimes, opsmode) do
      {:ok,
       Enum.map(tracks, fn track ->
         Enum.map(track, fn {latitude, longitude, altitude_km} ->
           %Geodetic{latitude: latitude, longitude: longitude, altitude_km: altitude_km}
         end)
       end)}
    end
  end

  @doc """
  Predict passes over a ground station for every satellite within a time window.

  Returns a flat list of passes across the whole constellation, each tagged with
  the fleet-order `:satellite_index` and the `:catalog_number` of the satellite
  it belongs to:

      {:ok, [%{
        satellite_index: non_neg_integer(),
        catalog_number: String.t() | nil,
        pass: %Sidereon.Pass{}
      }]}

  Passes are emitted satellite by satellite in fleet order, each satellite's
  passes ordered by rise time. This is the constellation companion to
  `Sidereon.Passes.predict/5`.

  A satellite whose search fails, such as one whose elements SGP4 refuses or one that
  decayed before the window, is the error of the call:
  `{:error, {:satellite, satellite_index, reason}}`. If several fail, a satellite with
  refused elements is named first, otherwise the one with the lowest index.
  `passes_detailed/5` keeps the passes of the other satellites and gives each failed one
  its own error, with the same reason.

  ## Options

    * `:min_elevation` - minimum peak elevation in degrees to keep a pass
      (default `0.0`); filters passes by peak elevation while leaving rise/set
      at `:elevation_mask_deg`
    * `:elevation_mask_deg` - AOS/LOS elevation mask crossing in degrees
      (default `0.0`)
    * `:step_seconds` - maximum sampling interval in seconds (default `4320`)
    * `:time_tolerance_seconds` - event refinement tolerance in seconds
      (default `0.0`, selecting the orbital-period search)
    * `:opsmode` - SGP4 operation mode, `:improved` (default) or `:afspc`

  `Sidereon.Passes.predict/5` describes which dips below the mask and short passes
  the search finds.

  A search takes at most `1.0e8` sampling steps for a satellite, a century at one step a
  minute, and fails for a satellite that needs more.

  A window that ends before it starts is refused with
  `{:error, {:invalid_input, "end_time", "before start_time"}}`; one with equal ends
  holds no pass.

  ## Examples

      start_dt = DateTime.utc_now()
      end_dt = DateTime.add(start_dt, 86_400, :second)
      {:ok, passes} = Sidereon.Constellation.passes(constellation, station, start_dt, end_dt)
      hd(passes).satellite_index
  """
  @spec passes(t(), map(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, [fleet_pass()]}
          | {:error, batch_error() | {:satellite, non_neg_integer(), detailed_pass_error()}}
  @option_keys @passes_keys
  def passes(%__MODULE__{} = constellation, station, start_dt, end_dt, opts \\ []) do
    with {:ok, %DateTime{} = start_dt} <- validate_datetime(start_dt, :start_dt),
         {:ok, %DateTime{} = end_dt} <- validate_datetime(end_dt, :end_dt),
         {:ok, options} <- validate_pass_options(opts),
         {:ok, elements_maps} <- constellation_elements_maps(constellation),
         {:ok, pass_terms} <-
           passes_nif(elements_maps, station, start_dt, end_dt, options) do
      {:ok, Enum.map(pass_terms, &decode_fleet_pass/1)}
    end
  end

  @doc """
  Predict typed, index-preserving per-satellite pass outcomes over a time window.
  Successful satellites retain an empty pass list; initialization and finder
  failures retain their complete typed cause at that satellite's fleet index. Elements
  that are out of range give the field and the reason there, such as
  `{:invalid_input, :eccentricity, "out of range"}`.
  A window that ends before it starts is refused as in `passes/5`.
  """
  @spec passes_detailed(t(), map(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, [detailed_fleet_pass()]} | {:error, batch_error()}
  @option_keys @passes_keys
  def passes_detailed(%__MODULE__{} = constellation, station, start_dt, end_dt, opts \\ []) do
    with {:ok, %DateTime{} = start_dt} <- validate_datetime(start_dt, :start_dt),
         {:ok, %DateTime{} = end_dt} <- validate_datetime(end_dt, :end_dt),
         {:ok, options} <- validate_pass_options(opts),
         {:ok, elements_maps} <- constellation_elements_maps(constellation),
         {:ok, outcomes} <- passes_detailed_nif(elements_maps, station, start_dt, end_dt, options) do
      {:ok,
       Enum.map(outcomes, fn
         {index, {:ok, {catalog_number, rows}}} ->
           passes =
             Enum.map(rows, fn {aos_us, los_us, max_elevation, culmination_us} ->
               %Pass{
                 rise: DateTime.from_unix!(aos_us, :microsecond),
                 set: DateTime.from_unix!(los_us, :microsecond),
                 max_elevation: max_elevation,
                 max_elevation_time: DateTime.from_unix!(culmination_us, :microsecond),
                 duration_seconds: (los_us - aos_us) / 1_000_000
               }
             end)

           %{satellite_index: index, value: %{catalog_number: catalog_number, passes: passes}, error: nil}

         {index, {:error, error}} ->
           %{satellite_index: index, value: nil, error: error}
       end)}
    end
  end

  @doc """
  Predict full-precision passes over a ground station for every satellite in the
  constellation within a time window.

  Returns a flat list of `%{satellite_index, catalog_number, pass}` maps where
  `pass` is a `%Sidereon.ExactPass{}`. A satellite whose search fails is the error of the
  call, `{:error, {:satellite, satellite_index, reason}}`, as in `passes/5`;
  `exact_passes_detailed/5` keeps the passes of the other satellites.

  ## Options

    * `:elevation_mask_deg` - AOS/LOS elevation mask in degrees (default `0.0`).
    * `:min_elevation` - optional peak-elevation filter in degrees.
    * `:coarse_step_seconds` or `:step_seconds` - maximum sampling step in
      seconds (default `4320.0`). Passing both is refused as a conflict.
    * `:time_tolerance_seconds` - event refinement tolerance in seconds
      (default `0.0`).
    * `:opsmode` - `:improved` (default, matching the engine) or `:afspc`.
    * `:parallel` - boolean (default `true`); parallel execution matches serial
      execution bit for bit.

  `Sidereon.Passes.predict/5` describes which dips below the mask and short passes
  the search finds.

  A search takes at most `1.0e8` sampling steps for a satellite, a century at one step a
  minute, and fails for a satellite that needs more. A window that ends before it starts
  is refused as in `passes/5`.

  Uses strict UT1 table coverage; call `exact_passes_detailed/5` to pass
  `:validity`.
  """
  @spec exact_passes(
          t(),
          map(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          keyword()
        ) :: {:ok, [fleet_exact_pass()]} | {:error, term()}
  def exact_passes(constellation, station, start_dt, end_dt, opts \\ []) do
    with {:ok, %__MODULE__{} = constellation} <-
           Terms.struct_of(constellation, __MODULE__, &{:invalid_field, :constellation, &1}),
         {:ok, station} <- validate_station_finite(station),
         {:ok, start_tuple} <- Terms.utc_datetime_nif_tuple(start_dt, &{:invalid_field, :start_dt, &1}),
         {:ok, end_tuple} <- Terms.utc_datetime_nif_tuple(end_dt, &{:invalid_field, :end_dt, &1}),
         {:ok, options} <- validate_exact_pass_options(opts, false),
         {:ok, elements_maps} <- constellation_elements_maps(constellation),
         {:ok, pass_terms} <-
           exact_passes_nif(elements_maps, station, start_tuple, end_tuple, options) do
      {:ok,
       Enum.map(pass_terms, fn {satellite_index, catalog_number, pass_tuple} ->
         %{
           satellite_index: satellite_index,
           catalog_number: catalog_number,
           pass: ExactPass.from_nif_tuple(pass_tuple)
         }
       end)}
    end
  end

  @doc """
  Predict typed, index-preserving per-satellite full-precision pass outcomes
  over a time window.

  Accepts all options of `exact_passes/5` plus `:validity` (`:strict` default,
  or `:permissive`). A window that ends before it starts is refused as in `passes/5`.
  """
  @spec exact_passes_detailed(
          t(),
          map(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          keyword()
        ) :: {:ok, [detailed_fleet_exact_pass()]} | {:error, term()}
  def exact_passes_detailed(constellation, station, start_dt, end_dt, opts \\ []) do
    with {:ok, %__MODULE__{} = constellation} <-
           Terms.struct_of(constellation, __MODULE__, &{:invalid_field, :constellation, &1}),
         {:ok, station} <- validate_station_finite(station),
         {:ok, start_tuple} <- Terms.utc_datetime_nif_tuple(start_dt, &{:invalid_field, :start_dt, &1}),
         {:ok, end_tuple} <- Terms.utc_datetime_nif_tuple(end_dt, &{:invalid_field, :end_dt, &1}),
         {:ok, options} <- validate_exact_pass_options(opts, true),
         {:ok, elements_maps} <- constellation_elements_maps(constellation),
         {:ok, outcomes} <-
           exact_passes_detailed_nif(elements_maps, station, start_tuple, end_tuple, options) do
      {:ok,
       Enum.map(outcomes, fn
         {index, {:ok, {catalog_number, rows, degraded}}} ->
           %{
             satellite_index: index,
             value: %{
               catalog_number: catalog_number,
               passes: Enum.map(rows, &ExactPass.from_nif_tuple/1),
               degraded: degraded
             },
             error: nil
           }

         {index, {:error, error}} ->
           %{satellite_index: index, value: nil, error: error}
       end)}
    end
  end

  @doc """
  Compute topocentric look-angle arcs from a ground station for every satellite
  over a shared list of full-precision instants.

  Options:

    * `:opsmode` - `:improved` (default, matching the engine) or `:afspc`.
    * `:parallel` - boolean (default `true`).

  Uses strict UT1 table coverage; call `look_angle_arcs_at_instants_detailed/4`
  to pass `:validity`.
  """
  @spec look_angle_arcs_at_instants(t(), map(), [Sidereon.Passes.instant_input()], keyword()) ::
          {:ok, [[LookAngle.t()]]} | {:error, term()}
  def look_angle_arcs_at_instants(constellation, station, instants, opts \\ []) do
    with {:ok, %__MODULE__{} = constellation} <-
           Terms.struct_of(constellation, __MODULE__, &{:invalid_field, :constellation, &1}),
         {:ok, station} <- validate_station_finite(station),
         {:ok, instant_terms} <- validate_instants(instants),
         {:ok, options} <- validate_look_angle_instant_options(opts, false),
         {:ok, elements_maps} <- constellation_elements_maps(constellation),
         {:ok, arcs} <-
           look_angle_arcs_at_instants_nif(elements_maps, station, instant_terms, options) do
      {:ok,
       Enum.map(arcs, fn arc ->
         Enum.map(arc, fn {azimuth, elevation, range_km} ->
           %LookAngle{azimuth: azimuth, elevation: elevation, range_km: range_km}
         end)
       end)}
    end
  end

  @doc """
  Compute typed, index-preserving look-angle arc outcomes for every satellite
  over a shared list of full-precision instants.

  Accepts `:opsmode`, `:parallel`, and `:validity` (`:strict` default, or
  `:permissive`).
  """
  @spec look_angle_arcs_at_instants_detailed(t(), map(), [Sidereon.Passes.instant_input()], keyword()) ::
          {:ok, [detailed_look_arc_at_instants()]} | {:error, term()}
  def look_angle_arcs_at_instants_detailed(constellation, station, instants, opts \\ []) do
    with {:ok, %__MODULE__{} = constellation} <-
           Terms.struct_of(constellation, __MODULE__, &{:invalid_field, :constellation, &1}),
         {:ok, station} <- validate_station_finite(station),
         {:ok, instant_terms} <- validate_instants(instants),
         {:ok, options} <- validate_look_angle_instant_options(opts, true),
         {:ok, elements_maps} <- constellation_elements_maps(constellation),
         {:ok, outcomes} <-
           look_angle_arcs_at_instants_detailed_nif(elements_maps, station, instant_terms, options) do
      {:ok,
       Enum.map(outcomes, fn
         {index, {:ok, {looks, degraded}}} ->
           %{
             satellite_index: index,
             value:
               Enum.map(looks, fn {azimuth, elevation, range_km} ->
                 %LookAngle{azimuth: azimuth, elevation: elevation, range_km: range_km}
               end),
             degraded: degraded,
             error: nil
           }

         {index, {:error, error}} ->
           %{satellite_index: index, value: nil, degraded: nil, error: error}
       end)}
    end
  end

  defp look_angle_arcs_detailed_nif(elements_maps, station, datetimes, opsmode) do
    case NIF.constellation_look_angle_arcs_detailed(
           elements_maps,
           station.latitude,
           station.longitude,
           station.altitude_m,
           Enum.map(datetimes, &UtcDateTime.to_nif_tuple/1),
           opsmode
         ) do
      {:error, error} -> {:error, error}
      outcomes -> {:ok, outcomes}
    end
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp ground_tracks_detailed_nif(elements_maps, datetimes, opsmode) do
    case NIF.constellation_ground_tracks_detailed(
           elements_maps,
           Enum.map(datetimes, &UtcDateTime.to_nif_tuple/1),
           opsmode
         ) do
      {:error, error} -> {:error, error}
      outcomes -> {:ok, outcomes}
    end
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp passes_detailed_nif(elements_maps, station, start_dt, end_dt, options) do
    case NIF.constellation_passes_detailed_with_options(
           elements_maps,
           station.latitude,
           station.longitude,
           station.altitude_m,
           UtcDateTime.to_nif_tuple(start_dt),
           UtcDateTime.to_nif_tuple(end_dt),
           options.min_elevation,
           options.elevation_mask_deg,
           options.step_seconds,
           options.time_tolerance_seconds,
           options.opsmode
         ) do
      {:error, error} -> {:error, error}
      outcomes -> {:ok, outcomes}
    end
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp validate_opsmode(opsmode) when opsmode in [:afspc, :improved], do: {:ok, opsmode}
  defp validate_opsmode(opsmode), do: {:error, {:invalid_option, {:opsmode, opsmode}}}

  defp validate_datetime(%DateTime{} = datetime, _field), do: {:ok, datetime}
  defp validate_datetime(value, field), do: {:error, {:invalid_field, field, value}}

  # Validate every entry up front so a non-`DateTime` element returns a tidy
  # `{:error, {:invalid_field, :datetimes, value}}` instead of raising inside
  # `UtcDateTime.to_nif_tuple/1` before the NIF rescue runs.
  defp validate_datetimes(datetimes) do
    Enum.reduce_while(datetimes, {:ok, datetimes}, fn
      %DateTime{}, acc -> {:cont, acc}
      value, _acc -> {:halt, {:error, {:invalid_field, :datetimes, value}}}
    end)
  end

  defp validate_pass_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      with :ok <- validate_pass_option_keys(opts),
           {:ok, min_elevation} <- optional_number(opts, :min_elevation, 0.0),
           {:ok, elevation_mask_deg} <- optional_finite_number(opts, :elevation_mask_deg, 0.0),
           {:ok, step_seconds} <- optional_positive_integer(opts, :step_seconds, 4320),
           {:ok, time_tolerance_seconds} <- optional_finite_number(opts, :time_tolerance_seconds, 0.0),
           {:ok, opsmode} <- validate_opsmode(SGP4.opsmode_option(opts)) do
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

  defp validate_pass_options(_opts), do: {:error, {:invalid_option, :opts}}

  defp validate_pass_option_keys(opts) do
    allowed = [:min_elevation, :elevation_mask_deg, :step_seconds, :time_tolerance_seconds, :opsmode]

    case Enum.find(opts, fn {key, _value} -> key not in allowed end) do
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

  defp look_angle_arcs_nif(elements_maps, station, datetimes, opsmode) do
    NIF.constellation_look_angle_arcs(
      elements_maps,
      station.latitude,
      station.longitude,
      station.altitude_m,
      Enum.map(datetimes, &UtcDateTime.to_nif_tuple/1),
      opsmode
    )
    |> NativeResult.wrap_value()
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp ground_tracks_nif(elements_maps, datetimes, opsmode) do
    NIF.constellation_ground_tracks(
      elements_maps,
      Enum.map(datetimes, &UtcDateTime.to_nif_tuple/1),
      opsmode
    )
    |> NativeResult.wrap_value()
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp passes_nif(elements_maps, station, start_dt, end_dt, options) do
    NIF.constellation_passes_with_options(
      elements_maps,
      station.latitude,
      station.longitude,
      station.altitude_m,
      UtcDateTime.to_nif_tuple(start_dt),
      UtcDateTime.to_nif_tuple(end_dt),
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

  defp decode_fleet_pass({satellite_index, catalog_number, aos_us, los_us, max_elevation, culmination_us}) do
    %{
      satellite_index: satellite_index,
      catalog_number: catalog_number,
      pass: %Pass{
        rise: DateTime.from_unix!(aos_us, :microsecond),
        set: DateTime.from_unix!(los_us, :microsecond),
        max_elevation: max_elevation,
        max_elevation_time: DateTime.from_unix!(culmination_us, :microsecond),
        duration_seconds: (los_us - aos_us) / 1_000_000
      }
    }
  end

  defp constellation_elements_maps(%__MODULE__{satellites: satellites}) do
    {element_maps, failures} =
      Enum.reduce(satellites, {[], []}, fn tle, {maps, errors} ->
        catalog_number = satellite_catalog_number(tle)

        case SGP4.to_nif_elements_map(tle) do
          {:ok, elements_map} -> {[elements_map | maps], errors}
          {:error, reason} -> {maps, [{catalog_number, {:error, reason}} | errors]}
        end
      end)

    case failures do
      [] -> {:ok, Enum.reverse(element_maps)}
      _ -> {:error, {:invalid_satellites, Enum.reverse(failures)}}
    end
  end

  defp visible_outcomes(constellation, station, datetime, opts) do
    min_elevation = Keyword.get(opts, :min_elevation, CoreDefaults.get(:passes, :min_elevation))
    validity = Keyword.get(opts, :validity, CoreDefaults.get(:time_tables, :validity))

    with {:ok, opsmode} <- validate_opsmode(SGP4.opsmode_option(opts)),
         {:ok, min_elevation} <-
           Numbers.finite_float(min_elevation, on_error: fn _ -> {:invalid_option, :min_elevation} end),
         {:ok, validity} <-
           Terms.member(validity, [:strict, :permissive], fn _ -> {:invalid_option, :validity} end),
         {:ok, elements_maps} <- constellation_elements_maps(constellation) do
      NIF.constellation_visible(
        elements_maps,
        station.latitude,
        station.longitude,
        station.altitude_m,
        UtcDateTime.to_nif_tuple(datetime),
        min_elevation,
        opsmode,
        validity
      )
    end
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp decode_visible({catalog_number, elevation, azimuth, range_km, position}) do
    %{
      catalog_number: catalog_number,
      elevation: elevation,
      azimuth: azimuth,
      range_km: range_km,
      position: position
    }
  end

  defp satellite_catalog_number(%Elements{catalog_number: catalog_number}), do: catalog_number

  defp validate_station_finite(%{} = station) when not is_struct(station) do
    with {:ok, latitude} <- required_finite_float(station, :latitude),
         {:ok, longitude} <- required_finite_float(station, :longitude),
         {:ok, altitude_m} <- required_finite_float(station, :altitude_m) do
      {:ok, %{latitude: latitude, longitude: longitude, altitude_m: altitude_m}}
    end
  end

  defp validate_station_finite(value), do: {:error, {:invalid_field, :station, value}}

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

  defp validate_exact_pass_options(opts, allow_validity?) do
    base = [
      :elevation_mask_deg,
      :min_elevation,
      :step_seconds,
      :coarse_step_seconds,
      :time_tolerance_seconds,
      :opsmode,
      :parallel
    ]

    allowed = if allow_validity?, do: [:validity | base], else: base
    unsupported = if allow_validity?, do: [], else: [:validity]

    with {:ok, opts} <-
           Options.validate(opts,
             allowed: allowed,
             unsupported: unsupported,
             conflicts: [{:step_seconds, :coarse_step_seconds}],
             on_error: &format_option_error/1
           ),
         {:ok, elevation_mask_deg} <- optional_finite_float_opt(opts, :elevation_mask_deg, 0.0),
         {:ok, min_elevation} <- optional_nullable_finite_float_opt(opts, :min_elevation),
         {:ok, coarse_step_seconds} <- optional_step_seconds_opt(opts),
         {:ok, time_tolerance_seconds} <- optional_finite_float_opt(opts, :time_tolerance_seconds, 0.0),
         {:ok, opsmode} <- validate_opsmode(SGP4.opsmode_option(opts)),
         {:ok, parallel} <-
           Terms.boolean(
             Keyword.get(opts, :parallel, CoreDefaults.get(:batch, :parallel)),
             &{:invalid_option, {:parallel, &1}}
           ),
         {:ok, validity} <-
           Terms.member(
             Keyword.get(opts, :validity, CoreDefaults.get(:time_tables, :validity)),
             [:strict, :permissive],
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
         parallel: parallel,
         validity: validity
       }}
    end
  end

  defp validate_look_angle_instant_options(opts, allow_validity?) do
    allowed = if allow_validity?, do: [:opsmode, :parallel, :validity], else: [:opsmode, :parallel]
    unsupported = if allow_validity?, do: [], else: [:validity]

    with {:ok, opts} <-
           Options.validate(opts,
             allowed: allowed,
             unsupported: unsupported,
             on_error: &format_option_error/1
           ),
         {:ok, opsmode} <- validate_opsmode(SGP4.opsmode_option(opts)),
         {:ok, parallel} <-
           Terms.boolean(
             Keyword.get(opts, :parallel, CoreDefaults.get(:batch, :parallel)),
             &{:invalid_option, {:parallel, &1}}
           ),
         {:ok, validity} <-
           Terms.member(
             Keyword.get(opts, :validity, CoreDefaults.get(:time_tables, :validity)),
             [:strict, :permissive],
             fn v ->
               {:invalid_option, {:validity, v}}
             end
           ) do
      {:ok, %{opsmode: opsmode, parallel: parallel, validity: validity}}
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

  defp exact_passes_nif(elements_maps, station, start_tuple, end_tuple, options) do
    NIF.constellation_exact_passes(
      elements_maps,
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
      options.validity,
      options.parallel
    )
    |> unwrap_nif_result()
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp exact_passes_detailed_nif(elements_maps, station, start_tuple, end_tuple, options) do
    NIF.constellation_exact_passes_detailed(
      elements_maps,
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
      options.validity,
      options.parallel
    )
    |> unwrap_nif_result()
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp look_angle_arcs_at_instants_nif(elements_maps, station, instant_terms, options) do
    NIF.constellation_look_angle_arcs_at_instants(
      elements_maps,
      station.latitude,
      station.longitude,
      station.altitude_m,
      instant_terms,
      options.opsmode,
      options.validity,
      options.parallel
    )
    |> unwrap_nif_result()
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp look_angle_arcs_at_instants_detailed_nif(elements_maps, station, instant_terms, options) do
    NIF.constellation_look_angle_arcs_at_instants_detailed(
      elements_maps,
      station.latitude,
      station.longitude,
      station.altitude_m,
      instant_terms,
      options.opsmode,
      options.validity,
      options.parallel
    )
    |> unwrap_nif_result()
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp unwrap_nif_result({:ok, value}), do: {:ok, value}
  defp unwrap_nif_result({:error, _} = err), do: err
  defp unwrap_nif_result(value), do: NativeResult.wrap_value(value)
end

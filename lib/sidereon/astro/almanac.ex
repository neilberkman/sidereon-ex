defmodule Sidereon.Astro.Almanac do
  @moduledoc """
  Almanac event finders.

  Event searches delegate to the core almanac module and return events tagged by
  UTC Unix microsecond epochs.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.Ephemeris
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.UtcDateTime
  alias Sidereon.Validation.{Numbers, Options, Terms}

  @type time :: DateTime.t() | NaiveDateTime.t() | {tuple(), tuple()}
  @type time_scale :: :tt | :tdb
  @type split_jd :: {number() | :infinity | :neg_infinity | :nan, number() | :infinity | :neg_infinity | :nan}

  @doc "Find equinoxes and solstices."
  def seasons(window, opts \\ []), do: seasons(:analytic, window, opts)

  @option_keys [:step_seconds, :time_tolerance_seconds]
  def seasons(:analytic, {start_time, end_time}, opts),
    do:
      call_events(
        :almanac_seasons_analytic,
        [UtcDateTime.to_nif_tuple(start_time), UtcDateTime.to_nif_tuple(end_time)],
        opts
      )

  def seasons(%Ephemeris{handle: handle}, {start_time, end_time}, opts),
    do:
      call_events(
        :almanac_seasons_spk,
        [handle, UtcDateTime.to_nif_tuple(start_time), UtcDateTime.to_nif_tuple(end_time)],
        opts
      )

  def seasons!(window, opts \\ []), do: bang(seasons(window, opts))
  def seasons!(source, window, opts), do: bang(seasons(source, window, opts))

  @doc "Find principal Moon phases."
  def moon_phases(window, opts \\ []), do: moon_phases(:analytic, window, opts)

  @option_keys [:step_seconds, :time_tolerance_seconds]
  def moon_phases(:analytic, {start_time, end_time}, opts),
    do:
      call_events(
        :almanac_moon_phases_analytic,
        [UtcDateTime.to_nif_tuple(start_time), UtcDateTime.to_nif_tuple(end_time)],
        opts
      )

  def moon_phases(%Ephemeris{handle: handle}, {start_time, end_time}, opts),
    do:
      call_events(
        :almanac_moon_phases_spk,
        [handle, UtcDateTime.to_nif_tuple(start_time), UtcDateTime.to_nif_tuple(end_time)],
        opts
      )

  def moon_phases!(window, opts \\ []), do: bang(moon_phases(window, opts))
  def moon_phases!(source, window, opts), do: bang(moon_phases(source, window, opts))

  @doc "Find planetary conjunctions or oppositions from an SPK kernel."
  @option_keys [:step_seconds, :time_tolerance_seconds]
  def planetary_events(%Ephemeris{handle: handle}, planet, kind, {start_time, end_time}, opts \\ []) do
    call_events(
      :almanac_planetary_events_spk,
      [handle, name(planet), name(kind), UtcDateTime.to_nif_tuple(start_time), UtcDateTime.to_nif_tuple(end_time)],
      opts
    )
  end

  def planetary_events!(kernel, planet, kind, window, opts \\ []),
    do: bang(planetary_events(kernel, planet, kind, window, opts))

  @doc "Find upper and lower meridian transits."
  def meridian_transits(body, station, window, opts \\ []),
    do: meridian_transits(:analytic, body, station, window, opts)

  @option_keys [:step_seconds, :time_tolerance_seconds]
  def meridian_transits(:analytic, body, station, {start_time, end_time}, opts) do
    {lat, lon, alt} = station_parts(station)

    call_events(
      :almanac_meridian_transits_analytic,
      [name(body), lat, lon, alt, UtcDateTime.to_nif_tuple(start_time), UtcDateTime.to_nif_tuple(end_time)],
      opts
    )
  end

  def meridian_transits(%Ephemeris{handle: handle}, body, station, {start_time, end_time}, opts) do
    {lat, lon, alt} = station_parts(station)

    call_events(
      :almanac_meridian_transits_spk,
      [handle, name(body), lat, lon, alt, UtcDateTime.to_nif_tuple(start_time), UtcDateTime.to_nif_tuple(end_time)],
      opts
    )
  end

  def meridian_transits!(body, station, window, opts \\ []), do: bang(meridian_transits(body, station, window, opts))

  def meridian_transits!(source, body, station, window, opts),
    do: bang(meridian_transits(source, body, station, window, opts))

  @doc """
  Find lunar and solar eclipses whose maxima fall inside the window. A window with equal
  ends holds none.
  """
  def lunar_solar_eclipses(window, opts \\ []), do: lunar_solar_eclipses(:analytic, window, opts)

  @option_keys [:step_seconds, :time_tolerance_seconds]
  def lunar_solar_eclipses(:analytic, {start_time, end_time}, opts),
    do:
      call_events(
        :almanac_lunar_solar_eclipses_analytic,
        [UtcDateTime.to_nif_tuple(start_time), UtcDateTime.to_nif_tuple(end_time)],
        opts
      )

  def lunar_solar_eclipses(%Ephemeris{handle: handle}, {start_time, end_time}, opts),
    do:
      call_events(
        :almanac_lunar_solar_eclipses_spk,
        [handle, UtcDateTime.to_nif_tuple(start_time), UtcDateTime.to_nif_tuple(end_time)],
        opts
      )

  def lunar_solar_eclipses!(window, opts \\ []), do: bang(lunar_solar_eclipses(window, opts))
  def lunar_solar_eclipses!(source, window, opts), do: bang(lunar_solar_eclipses(source, window, opts))

  @doc """
  Find equinoxes and solstices over a split-Julian-date window in `:tt` or `:tdb`.
  Accepts Julian dates in `[-1.0e9, 1.0e9]`, including dates before year 0 and negative JDs.

  The analytic source takes only dates within two Julian centuries of J2000.0, TT
  Julian dates `2378495.0` to `2524595.0` (the years 1800 to 2199). A window that
  reaches beyond returns an error; farther dates need a kernel.
  """
  @spec seasons_jd(time_scale(), {split_jd(), split_jd()}, keyword()) ::
          {:ok, [%{time_jd: {float(), float()}, scale: time_scale(), kind: atom()}]} | {:error, term()}
  def seasons_jd(scale, window, opts \\ []) do
    seasons_jd(:analytic, scale, window, opts)
  end

  @spec seasons_jd(:analytic | Ephemeris.t(), time_scale(), {split_jd(), split_jd()}, keyword()) ::
          {:ok, [%{time_jd: {float(), float()}, scale: time_scale(), kind: atom()}]} | {:error, term()}
  def seasons_jd(:analytic, scale, window, opts) do
    call_jd_events(:almanac_seasons_jd_analytic, [], scale, window, opts)
  end

  def seasons_jd(%Ephemeris{handle: handle}, scale, window, opts) do
    call_jd_events(:almanac_seasons_jd_spk, [handle], scale, window, opts)
  end

  def seasons_jd(_source, _scale, _window, _opts), do: {:error, :invalid_source}

  def seasons_jd!(scale, window, opts \\ []), do: bang(seasons_jd(scale, window, opts))
  def seasons_jd!(source, scale, window, opts), do: bang(seasons_jd(source, scale, window, opts))

  @doc """
  Find principal Moon phases over a split-Julian-date window in `:tt` or `:tdb`.

  The analytic source takes only dates within two Julian centuries of J2000.0, TT
  Julian dates `2378495.0` to `2524595.0` (the years 1800 to 2199). A window that
  reaches beyond returns an error; farther dates need a kernel.
  """
  @spec moon_phases_jd(time_scale(), {split_jd(), split_jd()}, keyword()) ::
          {:ok, [%{time_jd: {float(), float()}, scale: time_scale(), kind: atom()}]} | {:error, term()}
  def moon_phases_jd(scale, window, opts \\ []) do
    moon_phases_jd(:analytic, scale, window, opts)
  end

  @spec moon_phases_jd(:analytic | Ephemeris.t(), time_scale(), {split_jd(), split_jd()}, keyword()) ::
          {:ok, [%{time_jd: {float(), float()}, scale: time_scale(), kind: atom()}]} | {:error, term()}
  def moon_phases_jd(:analytic, scale, window, opts) do
    call_jd_events(:almanac_moon_phases_jd_analytic, [], scale, window, opts)
  end

  def moon_phases_jd(%Ephemeris{handle: handle}, scale, window, opts) do
    call_jd_events(:almanac_moon_phases_jd_spk, [handle], scale, window, opts)
  end

  def moon_phases_jd(_source, _scale, _window, _opts), do: {:error, :invalid_source}

  def moon_phases_jd!(scale, window, opts \\ []), do: bang(moon_phases_jd(scale, window, opts))
  def moon_phases_jd!(source, scale, window, opts), do: bang(moon_phases_jd(source, scale, window, opts))

  @doc """
  Compute the continuous Moon phase angle (`wrap360(L_moon - L_sun)`, degrees) at a
  split Julian date in `:tt` or `:tdb`.

  The analytic source takes only dates within two Julian centuries of J2000.0, as
  `moon_phases_jd/3`.
  """
  @spec moon_phase_deg_jd(time_scale(), split_jd()) :: {:ok, float()} | {:error, term()}
  def moon_phase_deg_jd(scale, at_jd) do
    moon_phase_deg_jd(:analytic, scale, at_jd)
  end

  @spec moon_phase_deg_jd(:analytic | Ephemeris.t(), time_scale(), split_jd()) ::
          {:ok, float()} | {:error, term()}
  def moon_phase_deg_jd(:analytic, scale, at_jd) do
    with {:ok, scale_term} <- validate_jd_scale(scale),
         {:ok, at_term} <- validate_split_jd(at_jd) do
      NIF.almanac_moon_phase_deg_jd_analytic(scale_term, at_term)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :almanac_moon_phase_deg_jd_analytic)
  end

  def moon_phase_deg_jd(%Ephemeris{handle: handle}, scale, at_jd) do
    with {:ok, scale_term} <- validate_jd_scale(scale),
         {:ok, at_term} <- validate_split_jd(at_jd) do
      NIF.almanac_moon_phase_deg_jd_spk(handle, scale_term, at_term)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :almanac_moon_phase_deg_jd_spk)
  end

  def moon_phase_deg_jd(_source, _scale, _at_jd), do: {:error, :invalid_source}

  def moon_phase_deg_jd!(scale, at_jd), do: bang(moon_phase_deg_jd(scale, at_jd))
  def moon_phase_deg_jd!(source, scale, at_jd), do: bang(moon_phase_deg_jd(source, scale, at_jd))

  @doc """
  Find lunar and solar eclipses whose maxima fall inside a split-Julian-date window
  in `:tt` or `:tdb`. A window with equal ends holds none.

  The analytic source takes only dates within two Julian centuries of J2000.0, TT
  Julian dates `2378495.0` to `2524595.0` (the years 1800 to 2199). A window that
  reaches beyond returns an error; farther dates need a kernel.
  """
  @spec lunar_solar_eclipses_jd(time_scale(), {split_jd(), split_jd()}, keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def lunar_solar_eclipses_jd(scale, window, opts \\ []) do
    lunar_solar_eclipses_jd(:analytic, scale, window, opts)
  end

  @spec lunar_solar_eclipses_jd(:analytic | Ephemeris.t(), time_scale(), {split_jd(), split_jd()}, keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def lunar_solar_eclipses_jd(:analytic, scale, window, opts) do
    call_jd_events(:almanac_lunar_solar_eclipses_jd_analytic, [], scale, window, opts)
  end

  def lunar_solar_eclipses_jd(%Ephemeris{handle: handle}, scale, window, opts) do
    call_jd_events(:almanac_lunar_solar_eclipses_jd_spk, [handle], scale, window, opts)
  end

  def lunar_solar_eclipses_jd(_source, _scale, _window, _opts), do: {:error, :invalid_source}

  def lunar_solar_eclipses_jd!(scale, window, opts \\ []), do: bang(lunar_solar_eclipses_jd(scale, window, opts))

  def lunar_solar_eclipses_jd!(source, scale, window, opts),
    do: bang(lunar_solar_eclipses_jd(source, scale, window, opts))

  @allowed_jd_event_options [:step_seconds, :time_tolerance_seconds]
  @unsupported_jd_event_options [:coarse_step_seconds, :max_grid_memory_bytes, :opsmode]

  defp call_jd_events(nif, prefix_args, scale, window, opts) do
    with {:ok, scale_term} <- validate_jd_scale(scale),
         {:ok, {start_term, end_term}} <- validate_jd_window(window),
         {:ok, step, tol} <- validate_jd_event_opts(nif, opts) do
      case apply(NIF, nif, prefix_args ++ [scale_term, start_term, end_term, step, tol]) do
        {:ok, rows} -> {:ok, Enum.map(rows, &jd_event_row/1)}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, nif)
  end

  defp validate_jd_scale(scale) do
    with {:ok, label} <- Terms.scale_label(scale, fn _ -> "almanac time scale must be :tt or :tdb" end) do
      case String.downcase(label) do
        "tt" -> {:ok, :tt}
        "tdb" -> {:ok, :tdb}
        _ -> {:error, "almanac time scale must be :tt or :tdb"}
      end
    end
  end

  defp validate_jd_window({start_jd, end_jd}) do
    with {:ok, s} <- validate_split_jd(start_jd),
         {:ok, e} <- validate_split_jd(end_jd) do
      {:ok, {s, e}}
    end
  end

  defp validate_jd_window(_other), do: {:error, "expected {start_jd, end_jd} split Julian date window"}

  defp validate_split_jd({whole, frac}) do
    with {:ok, w} <-
           Numbers.float_or_non_finite_atom(whole, on_error: fn _ -> "expected a numeric Julian date part" end),
         {:ok, f} <- Numbers.float_or_non_finite_atom(frac, on_error: fn _ -> "expected a numeric Julian date part" end) do
      {:ok, {w, f}}
    end
  end

  defp validate_split_jd(_other), do: {:error, "expected split Julian date tuple {jd_whole, fraction}"}

  defp validate_jd_event_opts(nif, opts) do
    with {:ok, opts} <-
           Options.validate(opts,
             allowed: @allowed_jd_event_options,
             unsupported: @unsupported_jd_event_options,
             on_error: fn
               {:unsupported, key} -> {:invalid_option, key}
               {:unknown, key} -> {:invalid_option, key}
               _ -> {:invalid_option, :opts}
             end
           ),
         {:ok, step} <-
           Numbers.finite_float(Keyword.get(opts, :step_seconds, default_step(nif)),
             on_error: fn _ -> {:invalid_option, :step_seconds} end
           ),
         {:ok, tol} <-
           Numbers.finite_float(Keyword.get(opts, :time_tolerance_seconds, 1.0),
             on_error: fn _ -> {:invalid_option, :time_tolerance_seconds} end
           ) do
      {:ok, step, tol}
    end
  end

  defp jd_event_row(%{kind: kind} = row), do: Map.put(row, :kind, kind_atom(kind))

  defp call_events(nif, args, opts) do
    step = Keyword.get(opts, :step_seconds, default_step(nif)) / 1.0
    tol = Keyword.get(opts, :time_tolerance_seconds, 1.0) / 1.0

    case apply(NIF, nif, args ++ [step, tol]) do
      {:ok, rows} -> {:ok, Enum.map(rows, &event_row/1)}
      {:error, _} = err -> err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, nif)
  end

  defp default_step(:almanac_moon_phases_analytic), do: 86_400.0
  defp default_step(:almanac_moon_phases_spk), do: 86_400.0
  defp default_step(:almanac_lunar_solar_eclipses_analytic), do: 86_400.0
  defp default_step(:almanac_lunar_solar_eclipses_spk), do: 86_400.0
  defp default_step(:almanac_meridian_transits_analytic), do: 1_800.0
  defp default_step(:almanac_meridian_transits_spk), do: 1_800.0
  defp default_step(_), do: 86_400.0

  defp event_row(%{unix_microseconds: us, kind: kind} = row),
    do: row |> Map.put(:time, DateTime.from_unix!(us, :microsecond)) |> Map.put(:kind, kind_atom(kind))

  defp event_row(%{maximum_unix_microseconds: us, kind: kind} = row),
    do: row |> Map.put(:maximum_time, DateTime.from_unix!(us, :microsecond)) |> Map.put(:kind, kind_atom(kind))

  defp name(value) when is_atom(value), do: Atom.to_string(value)
  defp name(value) when is_binary(value), do: value

  defp station_parts({lat, lon, alt}), do: {lat / 1.0, lon / 1.0, alt / 1.0}
  defp station_parts(%{latitude_deg: lat, longitude_deg: lon, altitude_km: alt}), do: station_parts({lat, lon, alt})

  defp kind_atom("march_equinox"), do: :march_equinox
  defp kind_atom("june_solstice"), do: :june_solstice
  defp kind_atom("september_equinox"), do: :september_equinox
  defp kind_atom("december_solstice"), do: :december_solstice
  defp kind_atom("new"), do: :new
  defp kind_atom("first_quarter"), do: :first_quarter
  defp kind_atom("full"), do: :full
  defp kind_atom("last_quarter"), do: :last_quarter
  defp kind_atom("conjunction"), do: :conjunction
  defp kind_atom("opposition"), do: :opposition
  defp kind_atom("upper"), do: :upper
  defp kind_atom("lower"), do: :lower
  defp kind_atom("lunar_penumbral"), do: :lunar_penumbral
  defp kind_atom("lunar_partial"), do: :lunar_partial
  defp kind_atom("lunar_total"), do: :lunar_total
  defp kind_atom("solar_partial"), do: :solar_partial
  defp kind_atom("solar_annular"), do: :solar_annular
  defp kind_atom("solar_total"), do: :solar_total
  defp kind_atom("solar_hybrid"), do: :solar_hybrid
  defp kind_atom(other), do: other

  defp bang({:ok, value}), do: value
  defp bang({:error, reason}), do: raise(ArgumentError, inspect(reason))
end

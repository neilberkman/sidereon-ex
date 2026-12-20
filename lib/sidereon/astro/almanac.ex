defmodule Sidereon.Astro.Almanac do
  @moduledoc """
  Almanac event finders.

  Event searches delegate to the core almanac module and return events tagged by
  UTC Unix microsecond epochs.
  """

  alias Sidereon.Ephemeris
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.UtcDateTime

  @type time :: DateTime.t() | NaiveDateTime.t() | {tuple(), tuple()}
  @type time_scale :: :tt | :tdb
  @type split_jd :: {number() | :infinity | :neg_infinity | :nan, number() | :infinity | :neg_infinity | :nan}

  @doc "Find equinoxes and solstices."
  def seasons(window, opts \\ []), do: seasons(:analytic, window, opts)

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

  @doc "Find lunar and solar eclipses whose maxima fall inside the window."
  def lunar_solar_eclipses(window, opts \\ []), do: lunar_solar_eclipses(:analytic, window, opts)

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
  """
  @spec seasons_jd(time_scale(), {split_jd(), split_jd()}, keyword()) ::
          {:ok, [%{time_jd: {float(), float()}, scale: time_scale(), kind: atom()}]} | {:error, term()}
  def seasons_jd(scale, {start_jd, end_jd}, opts \\ []) when is_atom(scale) or is_binary(scale) do
    seasons_jd(:analytic, scale, {start_jd, end_jd}, opts)
  end

  @spec seasons_jd(:analytic | Ephemeris.t(), time_scale(), {split_jd(), split_jd()}, keyword()) ::
          {:ok, [%{time_jd: {float(), float()}, scale: time_scale(), kind: atom()}]} | {:error, term()}
  def seasons_jd(:analytic, scale, {start_jd, end_jd}, opts) do
    call_jd_events(:almanac_seasons_jd_analytic, [scale, start_jd, end_jd], opts)
  end

  def seasons_jd(%Ephemeris{handle: handle}, scale, {start_jd, end_jd}, opts) do
    call_jd_events(:almanac_seasons_jd_spk, [handle, scale, start_jd, end_jd], opts)
  end

  def seasons_jd!(scale, window, opts \\ []), do: bang(seasons_jd(scale, window, opts))
  def seasons_jd!(source, scale, window, opts), do: bang(seasons_jd(source, scale, window, opts))

  @doc """
  Find principal Moon phases over a split-Julian-date window in `:tt` or `:tdb`.
  """
  @spec moon_phases_jd(time_scale(), {split_jd(), split_jd()}, keyword()) ::
          {:ok, [%{time_jd: {float(), float()}, scale: time_scale(), kind: atom()}]} | {:error, term()}
  def moon_phases_jd(scale, {start_jd, end_jd}, opts \\ []) when is_atom(scale) or is_binary(scale) do
    moon_phases_jd(:analytic, scale, {start_jd, end_jd}, opts)
  end

  @spec moon_phases_jd(:analytic | Ephemeris.t(), time_scale(), {split_jd(), split_jd()}, keyword()) ::
          {:ok, [%{time_jd: {float(), float()}, scale: time_scale(), kind: atom()}]} | {:error, term()}
  def moon_phases_jd(:analytic, scale, {start_jd, end_jd}, opts) do
    call_jd_events(:almanac_moon_phases_jd_analytic, [scale, start_jd, end_jd], opts)
  end

  def moon_phases_jd(%Ephemeris{handle: handle}, scale, {start_jd, end_jd}, opts) do
    call_jd_events(:almanac_moon_phases_jd_spk, [handle, scale, start_jd, end_jd], opts)
  end

  def moon_phases_jd!(scale, window, opts \\ []), do: bang(moon_phases_jd(scale, window, opts))
  def moon_phases_jd!(source, scale, window, opts), do: bang(moon_phases_jd(source, scale, window, opts))

  @doc """
  Compute the continuous Moon phase angle (`wrap360(L_moon - L_sun)`, degrees) at a
  split Julian date in `:tt` or `:tdb`.
  """
  @spec moon_phase_deg_jd(time_scale(), split_jd()) :: {:ok, float()} | {:error, term()}
  def moon_phase_deg_jd(scale, at_jd) when is_atom(scale) or is_binary(scale) do
    moon_phase_deg_jd(:analytic, scale, at_jd)
  end

  @spec moon_phase_deg_jd(:analytic | Ephemeris.t(), time_scale(), split_jd()) ::
          {:ok, float()} | {:error, term()}
  def moon_phase_deg_jd(:analytic, scale, at_jd) do
    NIF.almanac_moon_phase_deg_jd_analytic(scale, at_jd)
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :almanac_moon_phase_deg_jd_analytic)
  end

  def moon_phase_deg_jd(%Ephemeris{handle: handle}, scale, at_jd) do
    NIF.almanac_moon_phase_deg_jd_spk(handle, scale, at_jd)
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :almanac_moon_phase_deg_jd_spk)
  end

  def moon_phase_deg_jd!(scale, at_jd), do: bang(moon_phase_deg_jd(scale, at_jd))
  def moon_phase_deg_jd!(source, scale, at_jd), do: bang(moon_phase_deg_jd(source, scale, at_jd))

  @doc """
  Find lunar and solar eclipses whose maxima fall inside a split-Julian-date window
  in `:tt` or `:tdb`.
  """
  @spec lunar_solar_eclipses_jd(time_scale(), {split_jd(), split_jd()}, keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def lunar_solar_eclipses_jd(scale, {start_jd, end_jd}, opts \\ []) when is_atom(scale) or is_binary(scale) do
    lunar_solar_eclipses_jd(:analytic, scale, {start_jd, end_jd}, opts)
  end

  @spec lunar_solar_eclipses_jd(:analytic | Ephemeris.t(), time_scale(), {split_jd(), split_jd()}, keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def lunar_solar_eclipses_jd(:analytic, scale, {start_jd, end_jd}, opts) do
    call_jd_events(:almanac_lunar_solar_eclipses_jd_analytic, [scale, start_jd, end_jd], opts)
  end

  def lunar_solar_eclipses_jd(%Ephemeris{handle: handle}, scale, {start_jd, end_jd}, opts) do
    call_jd_events(:almanac_lunar_solar_eclipses_jd_spk, [handle, scale, start_jd, end_jd], opts)
  end

  def lunar_solar_eclipses_jd!(scale, window, opts \\ []), do: bang(lunar_solar_eclipses_jd(scale, window, opts))

  def lunar_solar_eclipses_jd!(source, scale, window, opts),
    do: bang(lunar_solar_eclipses_jd(source, scale, window, opts))

  @allowed_jd_event_options [:step_seconds, :time_tolerance_seconds]

  defp call_jd_events(nif, args, opts) do
    with {:ok, step, tol} <- validate_jd_event_opts(nif, opts) do
      case apply(NIF, nif, args ++ [step, tol]) do
        {:ok, rows} -> {:ok, Enum.map(rows, &jd_event_row/1)}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, nif)
  end

  defp validate_jd_event_opts(nif, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Enum.find(Keyword.keys(opts), &(&1 not in @allowed_jd_event_options)) do
        nil ->
          step_val = Keyword.get(opts, :step_seconds, default_step(nif))
          tol_val = Keyword.get(opts, :time_tolerance_seconds, 1.0)

          cond do
            not is_number(step_val) -> {:error, {:invalid_option, :step_seconds}}
            not is_number(tol_val) -> {:error, {:invalid_option, :time_tolerance_seconds}}
            true -> {:ok, step_val / 1.0, tol_val / 1.0}
          end

        unknown ->
          {:error, {:invalid_option, unknown}}
      end
    else
      {:error, {:invalid_option, :opts}}
    end
  end

  defp validate_jd_event_opts(_nif, _opts), do: {:error, {:invalid_option, :opts}}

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

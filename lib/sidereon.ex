defmodule Sidereon do
  @moduledoc """
  Satellite toolkit for Elixir. SGP4 orbit propagation, coordinate
  transformations, and ground station pass prediction.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CCSDS.Error
  alias Sidereon.Format.TLE
  alias Sidereon.Geodesic.GeodesicError
  alias Sidereon.GNSS.Constellation, as: GNSSConstellation
  alias Sidereon.GNSS.PrecisePositioning
  alias Sidereon.GNSS.RINEX.Clock
  alias Sidereon.GNSS.RTCM
  alias Sidereon.GNSS.RTK
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.UtcDateTime
  alias Sidereon.Validation.NativeResult
  alias Sidereon.Validation.Numbers

  @type vec3 :: {number(), number(), number()}
  @type ground_station :: %{
          latitude: number(),
          longitude: number(),
          altitude_m: number()
        }
  @type gcrs_state :: %{position: vec3(), velocity: vec3()}

  @typedoc """
  The reason a function returns in `{:error, reason}`, in place of raising, when
  a native call could not take one of its arguments.

    * `{:invalid_argument, native_call}` - the call could not decode an
      argument: a value of another type, a map without a key the call reads,
      an integer outside the range the call accepts, or a reference to another
      kind of resource. `native_call` names the call.
    * `{:arithmetic_error, native_call}` - arithmetic around the call failed,
      as `value / 1.0` does when an argument that must be a number is not one.
  """
  @type argument_error :: {:invalid_argument, atom()} | {:arithmetic_error, atom()}

  @doc """
  Parse a Two-Line Element set.

  Returns `{:ok, %Sidereon.Elements{}}` or `{:error, reason}`. Takes the
  `:policy` option of `Sidereon.Format.TLE.parse/3`: `:strict` (default)
  refuses a line whose column 69 disagrees with its checksum, and `:lenient`
  reads it and logs the finding.

  ## Examples

      iex> {:ok, el} = Sidereon.parse_tle(
      ...>   "1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993",
      ...>   "2 25544  51.6414 295.8524 0003435 262.6267 204.2868 15.54005638121106"
      ...> )
      iex> el.catalog_number
      "25544"

  """
  @spec parse_tle(String.t(), String.t(), keyword()) ::
          {:ok, Sidereon.Elements.t()}
          | {:error, Error.tle() | {:invalid_field, :policy, term()} | {:invalid_option, atom()}}
  defdelegate parse_tle(line1, line2, opts \\ []), to: TLE, as: :parse

  @doc """
  Parse a multi-record TLE file (CelesTrak / Space-Track style) into named satellites.

  Handles bare two-line sets, three-line name+line1+line2 sets, and CelesTrak
  `0 NAME` markers, tolerating blank lines and CRLF. Returns
  `{:ok, %{satellites: satellites, rejected: rejected, skipped: n}}`, where each
  satellite's `tle` is ready for `propagate/2`, `look_angle/3`, etc., `rejected`
  lists every other non-blank line with its line number and reason, and
  `skipped` is the number of rejected entries. Takes the `:policy` option of
  `Sidereon.Format.TLE.parse_file/2`.

  ## Examples

      iex> text = \"\"\"
      ...> ISS (ZARYA)
      ...> 1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993
      ...> 2 25544  51.6414 295.8524 0003435 262.6267 204.2868 15.54005638121106
      ...> \"\"\"
      iex> {:ok, %{satellites: [sat], skipped: 0}} = Sidereon.parse_tle_file(text)
      iex> sat.name
      "ISS (ZARYA)"

  """
  @spec parse_tle_file(String.t(), keyword()) ::
          {:ok,
           %{
             satellites: [TLE.file_satellite()],
             rejected: [TLE.rejected_record()],
             skipped: non_neg_integer()
           }}
          | {:error, {:invalid_field, :policy, term()} | {:invalid_option, atom()}}
  defdelegate parse_tle_file(text, opts \\ []), to: TLE, as: :parse_file

  @doc """
  Propagate orbital elements to a specific datetime, returning TEME position and velocity.

  Returns `{:ok, %Sidereon.TemeState{}}` with position in km and velocity in km/s,
  or `{:error, reason}`.

  ## Examples

      iex> {:ok, el} = Sidereon.parse_tle(
      ...>   "1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993",
      ...>   "2 25544  51.6414 295.8524 0003435 262.6267 204.2868 15.54005638121106"
      ...> )
      iex> {:ok, teme} = Sidereon.propagate(el, ~U[2018-07-04 00:00:00Z])
      iex> {x, _y, _z} = teme.position
      iex> x > 3000 and x < 4000
      true

  """
  @spec propagate(Sidereon.Elements.t(), Sidereon.SGP4.utc_time(), keyword()) ::
          {:ok, Sidereon.TemeState.t()} | {:error, Sidereon.SGP4.propagation_error() | term()}
  defdelegate propagate(tle, datetime, opts \\ []), to: Sidereon.SGP4

  @doc """
  Predict visible passes of a satellite over a ground station.

  See `Sidereon.Passes.predict/5` for full documentation.
  """
  @spec predict_passes(
          Sidereon.Elements.t(),
          Sidereon.Passes.ground_station(),
          DateTime.t(),
          DateTime.t(),
          keyword()
        ) ::
          {:ok, [Sidereon.Pass.t()]} | {:error, Sidereon.Passes.predict_error()}
  defdelegate predict_passes(tle, ground_station, start_time, end_time, opts \\ []),
    to: Sidereon.Passes,
    as: :predict

  @doc """
  Predict visible passes over a ground station retaining full-precision event
  instants (`%Sidereon.ExactPass{}`).

  See `Sidereon.Passes.predict_exact/5` for full documentation.
  """
  @spec predict_exact_passes(
          Sidereon.Elements.t(),
          Sidereon.Passes.ground_station(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          keyword()
        ) ::
          {:ok, [Sidereon.ExactPass.t()]} | {:error, Sidereon.Passes.predict_error()}
  defdelegate predict_exact_passes(tle, ground_station, start_time, end_time, opts \\ []),
    to: Sidereon.Passes,
    as: :predict_exact

  @doc """
  Predict full-precision visible passes under an explicit UT1 validity mode.

  See `Sidereon.Passes.predict_exact_with_validity/5` for full documentation.
  """
  @spec predict_exact_passes_with_validity(
          Sidereon.Elements.t(),
          Sidereon.Passes.ground_station(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          DateTime.t() | NaiveDateTime.t() | tuple(),
          keyword()
        ) ::
          {:ok, %{passes: [Sidereon.ExactPass.t()], degraded: Sidereon.Passes.degrade_reason()}}
          | {:error, Sidereon.Passes.predict_error()}
  defdelegate predict_exact_passes_with_validity(tle, ground_station, start_time, end_time, opts \\ []),
    to: Sidereon.Passes,
    as: :predict_exact_with_validity

  @doc """
  Convert a full-precision pass instant to a UTC `Sidereon.GNSS.Time.RtklibEpoch`.

  See `Sidereon.Passes.pass_instant_to_utc_epoch/1`.
  """
  @spec pass_instant_to_utc_epoch(Sidereon.Passes.instant_input()) ::
          {:ok, RtklibEpoch.t()} | {:error, term()}
  defdelegate pass_instant_to_utc_epoch(instant), to: Sidereon.Passes

  @doc """
  Compute the topocentric look angle from a ground station to a satellite at a
  full-precision instant.

  See `Sidereon.Passes.look_angle_at_instant/4`.
  """
  @spec look_angle_at_instant(
          Sidereon.Elements.t(),
          Sidereon.Passes.instant_input(),
          Sidereon.Passes.ground_station(),
          keyword()
        ) :: {:ok, Sidereon.LookAngle.t()} | {:error, term()}
  defdelegate look_angle_at_instant(tle, instant, ground_station, opts \\ []), to: Sidereon.Passes

  @doc """
  Compute the topocentric look angle at a full-precision instant under an
  explicit UT1 validity mode.

  See `Sidereon.Passes.look_angle_at_instant_with_validity/4`.
  """
  @spec look_angle_at_instant_with_validity(
          Sidereon.Elements.t(),
          Sidereon.Passes.instant_input(),
          Sidereon.Passes.ground_station(),
          keyword()
        ) ::
          {:ok, %{look_angle: Sidereon.LookAngle.t(), degraded: Sidereon.Passes.degrade_reason()}}
          | {:error, term()}
  defdelegate look_angle_at_instant_with_validity(tle, instant, ground_station, opts \\ []),
    to: Sidereon.Passes

  @doc """
  Compute topocentric look angles for one satellite over a list of
  full-precision instants.

  See `Sidereon.Passes.look_angle_arc_at_instants/4`.
  """
  @spec look_angle_arc_at_instants(
          Sidereon.Elements.t(),
          [Sidereon.Passes.instant_input()],
          Sidereon.Passes.ground_station(),
          keyword()
        ) :: {:ok, [Sidereon.LookAngle.t()]} | {:error, term()}
  defdelegate look_angle_arc_at_instants(tle, instants, ground_station, opts \\ []), to: Sidereon.Passes

  @doc """
  Compute topocentric look angles for one satellite over a list of
  full-precision instants under an explicit UT1 validity mode.

  See `Sidereon.Passes.look_angle_arc_at_instants_with_validity/4`.
  """
  @spec look_angle_arc_at_instants_with_validity(
          Sidereon.Elements.t(),
          [Sidereon.Passes.instant_input()],
          Sidereon.Passes.ground_station(),
          keyword()
        ) ::
          {:ok, %{look_angles: [Sidereon.LookAngle.t()], degraded: Sidereon.Passes.degrade_reason()}}
          | {:error, term()}
  defdelegate look_angle_arc_at_instants_with_validity(tle, instants, ground_station, opts \\ []),
    to: Sidereon.Passes

  @doc """
  Compute the angle between satellite nadir and the Sun direction.

  See `Sidereon.Angles.sun_angle/2` for details.
  """
  @spec sun_angle(vec3(), vec3()) :: float() | {:error, :invalid_input}
  defdelegate sun_angle(satellite_gcrs_position, sun_position_from_earth),
    to: Sidereon.Angles

  @doc """
  Compute the angle between satellite nadir and the Moon direction.

  See `Sidereon.Angles.moon_angle/2` for details.
  """
  @spec moon_angle(vec3(), vec3()) :: float() | {:error, :invalid_input}
  defdelegate moon_angle(satellite_gcrs_position, moon_position_from_earth),
    to: Sidereon.Angles

  @doc """
  Solve the WGS84 inverse geodesic problem.

  See `Sidereon.Geodesic.inverse/4` for details.
  """
  @spec geodesic_inverse(number(), number(), number(), number()) ::
          {:ok, Sidereon.Geodesic.inverse_result()} | {:error, GeodesicError.t()}
  defdelegate geodesic_inverse(lat1_deg, lon1_deg, lat2_deg, lon2_deg),
    to: Sidereon.Geodesic,
    as: :inverse

  @doc """
  Solve the WGS84 direct geodesic problem.

  See `Sidereon.Geodesic.direct/4` for details.
  """
  @spec geodesic_direct(number(), number(), number(), number()) ::
          {:ok, Sidereon.Geodesic.direct_result()} | {:error, GeodesicError.t()}
  defdelegate geodesic_direct(lat1_deg, lon1_deg, azi1_deg, s12_m),
    to: Sidereon.Geodesic,
    as: :direct

  @doc "See `Sidereon.Geodesic.inverse_detailed/4`."
  defdelegate geodesic_inverse_detailed(lat1_deg, lon1_deg, lat2_deg, lon2_deg),
    to: Sidereon.Geodesic,
    as: :inverse_detailed

  @doc "See `Sidereon.Geodesic.direct_detailed/4`."
  defdelegate geodesic_direct_detailed(lat1_deg, lon1_deg, azi1_deg, s12_m), to: Sidereon.Geodesic, as: :direct_detailed

  defdelegate find_tca_candidates(
                primary_line1,
                primary_line2,
                secondary_line1,
                secondary_line2,
                window_start_jd,
                window_end_jd,
                opts \\ []
              ),
              to: Sidereon.Conjunction

  @doc """
  Find local TCA candidates and compute collision probability at each TCA.

  Supplied `:primary_covariance_km2` and `:secondary_covariance_km2` matrices
  must be in **GCRS** (km²); rotate TEME covariances with
  `teme_to_gcrs_position_covariance/2`. See `Sidereon.Conjunction.find_tca_conjunctions/8`.
  """
  defdelegate find_tca_conjunctions(
                primary_line1,
                primary_line2,
                secondary_line1,
                secondary_line2,
                window_start_jd,
                window_end_jd,
                hard_body_radius_km,
                opts \\ []
              ),
              to: Sidereon.Conjunction

  defdelegate screen_tca_candidates(
                primary_line1,
                primary_line2,
                secondaries,
                window_start_jd,
                window_end_jd,
                miss_distance_threshold_km,
                opts \\ []
              ),
              to: Sidereon.Conjunction

  @doc """
  Screen one primary TLE against a secondary catalog and compute collision
  probability for each hit.

  Supplied `:primary_covariance_km2` and `:secondary_covariance_km2` matrices
  must be in **GCRS** (km²); rotate TEME covariances with
  `teme_to_gcrs_position_covariance/2`. See `Sidereon.Conjunction.screen_tca_conjunctions/8`.
  """
  defdelegate screen_tca_conjunctions(
                primary_line1,
                primary_line2,
                secondaries,
                window_start_jd,
                window_end_jd,
                miss_distance_threshold_km,
                hard_body_radius_km,
                opts \\ []
              ),
              to: Sidereon.Conjunction

  @doc """
  Rotate a 3x3 TEME position covariance matrix (km²) into **GCRS** at a split
  Julian date or TCA candidate epoch.

  See `Sidereon.Conjunction.teme_to_gcrs_position_covariance/2`.
  """
  defdelegate teme_to_gcrs_position_covariance(covariance_teme_km2, time),
    to: Sidereon.Conjunction

  defdelegate solve_rtk_float(config), to: RTK
  defdelegate solve_rtk_fixed(config), to: RTK

  defdelegate solve_ppp_float(sp3, epochs, initial_state, opts \\ []),
    to: PrecisePositioning

  defdelegate solve_ppp_fixed(sp3, epochs, float_solution, opts \\ []),
    to: PrecisePositioning

  defdelegate lambda_ils_search(float_cycles, covariance, ratio_threshold \\ 3.0),
    to: Sidereon.ILS

  defdelegate bounded_ils_search(
                float_cycles,
                covariance,
                radius \\ 1,
                candidate_limit \\ Sidereon.CoreDefaults.get(:bounded_search, :candidate_limit),
                ratio_threshold \\ 3.0
              ),
              to: Sidereon.ILS

  defdelegate decode_rtcm(data), to: RTCM, as: :decode
  defdelegate decode_rtcm_stream(data), to: RTCM, as: :decode_stream
  defdelegate decode_rtcm_message(body), to: RTCM, as: :decode_message
  defdelegate decode_rtcm_frame(frame), to: RTCM, as: :decode_frame
  defdelegate encode_rtcm(message), to: RTCM, as: :encode
  defdelegate encode_rtcm_frame(message_or_body), to: RTCM, as: :encode_frame
  defdelegate rtcm_message_number(body), to: RTCM, as: :message_number
  defdelegate rtcm_lli_bits, to: RTCM, as: :lli_bits
  defdelegate rtcm_minimum_lock_time_ms(kind, indicator), to: RTCM, as: :minimum_lock_time_ms

  defdelegate rtcm_derive_lli(previous_min, elapsed_ms, current_min, half_cycle?),
    to: RTCM,
    as: :derive_lli

  defdelegate rtcm_msm_epoch_dt_ms(system, previous, current), to: RTCM, as: :msm_epoch_dt_ms

  defdelegate rtcm_msm_signal_rinex_code(system, signal_id),
    to: RTCM,
    as: :msm_signal_rinex_code

  defdelegate rtcm_msm_lli(messages), to: RTCM, as: :msm_lli

  defdelegate parse_rinex_clock(text), to: Clock, as: :parse
  defdelegate load_rinex_clock(path), to: Clock, as: :load
  defdelegate parse_rinex_clock_lossy(text), to: Clock, as: :parse_lossy
  defdelegate load_rinex_clock_lossy(path), to: Clock, as: :load_lossy
  defdelegate rinex_clock_to_string(clock), to: Clock, as: :to_rinex_string
  defdelegate write_rinex_clock(clock, path), to: Clock, as: :write
  defdelegate from_celestrak_json(json, system \\ :gps), to: GNSSConstellation
  defdelegate from_celestrak_json_lenient(json, system \\ :gps), to: GNSSConstellation
  defdelegate from_celestrak_omm_lenient(json, system \\ :gps), to: GNSSConstellation

  @doc """
  Compute Sun and Moon ECI vectors for UTC Unix microsecond epochs.
  """
  @spec sun_moon_eci([integer()]) ::
          {:ok, %{sun: [vec3()], moon: [vec3()]}} | {:error, term()}
  def sun_moon_eci(epochs_unix_us) when is_list(epochs_unix_us) do
    case NIF.sun_moon_eci_batch(epochs_unix_us) do
      {:error, reason} -> {:error, reason}
      {sun, moon} -> {:ok, %{sun: sun, moon: moon}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sun_moon_eci_batch)
  end

  @doc """
  Compute Sun and Moon ECEF vectors for UTC Unix microsecond epochs.

  The option `:polar_motion` is the pole `{xp_rad, yp_rad}` for all epochs; without it the
  pole is at zero.
  """
  @spec sun_moon_ecef([integer()], keyword()) ::
          {:ok, %{sun: [vec3()], moon: [vec3()]}} | {:error, term()}
  @option_keys [:polar_motion]
  def sun_moon_ecef(epochs_unix_us, opts \\ []) when is_list(epochs_unix_us) do
    pole = Keyword.get(opts, :polar_motion)

    with {:ok, pole} <-
           if(is_nil(pole),
             do: {:ok, nil},
             else: Numbers.finite_pair(pole, on_error: fn _ -> {:invalid_option, :polar_motion} end)
           ),
         {sun, moon} when is_list(sun) <- NIF.sun_moon_ecef_batch(epochs_unix_us, pole),
         do: {:ok, %{sun: sun, moon: moon}}
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sun_moon_ecef_batch)
  end

  @doc """
  Compute solid-earth tide station displacement in metres, ECEF.

  Options:

    * `:constants` - the diurnal Step 2 constants: `:conventions` (default), the
      IERS Conventions (2010) Chapter 7 values, or `:iers_routine`, the values
      the IERS `DEHANTTIDEINEL` routine carries, for comparison with it.
  """
  @spec solid_earth_tide(vec3(), integer(), integer(), integer(), number(), vec3(), vec3(), keyword()) ::
          {:ok, vec3()} | {:error, term()}
  @option_keys [:constants]
  def solid_earth_tide(station_ecef_m, year, month, day, fhr, sun_ecef_m, moon_ecef_m, opts \\ []) do
    with {:ok, station} <- public_vec3(station_ecef_m, :station_ecef_m),
         {:ok, sun} <- public_vec3(sun_ecef_m, :sun_ecef_m),
         {:ok, moon} <- public_vec3(moon_ecef_m, :moon_ecef_m),
         {:ok, constants} <- solid_earth_tide_constants(Keyword.get(opts, :constants, :conventions)) do
      {x, y, z} = station

      NIF.solid_earth_tide(x, y, z, year, month, day, fhr / 1.0, sun, moon, constants)
      |> NativeResult.wrap_value()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :solid_earth_tide)
  end

  defp solid_earth_tide_constants(:conventions), do: {:ok, "conventions"}
  defp solid_earth_tide_constants(:iers_routine), do: {:ok, "iers_routine"}
  defp solid_earth_tide_constants(_other), do: {:error, {:invalid_option, :constants}}

  @doc """
  Compute solid-earth pole tide station displacement in metres, ECEF.
  """
  @spec solid_earth_pole_tide(vec3(), integer(), integer(), integer(), number(), number(), number()) ::
          {:ok, vec3()} | {:error, term()}
  def solid_earth_pole_tide(station_ecef_m, year, month, day, fhr, xp_arcsec, yp_arcsec) do
    with {:ok, {x, y, z}} <- public_vec3(station_ecef_m, :station_ecef_m) do
      NIF.solid_earth_pole_tide(
        x,
        y,
        z,
        year,
        month,
        day,
        fhr / 1.0,
        xp_arcsec / 1.0,
        yp_arcsec / 1.0
      )
      |> NativeResult.wrap_value()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :solid_earth_pole_tide)
  end

  @doc """
  Compute ocean tide loading station displacement in metres, ECEF.
  """
  @spec ocean_tide_loading(vec3(), integer(), integer(), integer(), number(), [[number()]], [[number()]]) ::
          {:ok, vec3()} | {:error, term()}
  def ocean_tide_loading(station_ecef_m, year, month, day, fhr, amplitude_m, phase_deg) do
    with {:ok, {x, y, z}} <- public_vec3(station_ecef_m, :station_ecef_m),
         {:ok, amplitude_m} <- public_matrix(amplitude_m, :amplitude_m),
         {:ok, phase_deg} <- public_matrix(phase_deg, :phase_deg) do
      case NIF.ocean_tide_loading(x, y, z, year, month, day, fhr / 1.0, amplitude_m, phase_deg) do
        {:error, _reason} = error -> error
        displacement -> {:ok, displacement}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ocean_tide_loading)
  end

  @doc """
  Compute ocean loading displacement in ECEF metres with the 11-constituent IERS ARG2 model.
  Supply three rows of eleven amplitudes in metres and phases in degrees.
  """
  @spec ocean_tide_loading_arg2(vec3(), integer(), integer(), integer(), number(), [[number()]], [[number()]]) ::
          {:ok, vec3()} | {:error, term()}
  def ocean_tide_loading_arg2(station_ecef_m, year, month, day, fhr, amplitude_m, phase_deg) do
    with {:ok, station} <- public_vec3(station_ecef_m, :station_ecef_m),
         {:ok, amplitudes} <- public_matrix(amplitude_m, :amplitude_m),
         {:ok, phases} <- public_matrix(phase_deg, :phase_deg) do
      case NIF.ocean_tide_loading_arg2(station, {year, month, day}, fhr / 1.0, amplitudes, phases) do
        {:ok, _} = result -> result
        {:error, fields} -> {:error, {:station_tide, fields}}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ocean_tide_loading_arg2)
  end

  @doc """
  Compute ocean tide loading station displacement in metres, ECEF, using RTKLIB's HARDISP model.
  """
  @spec ocean_tide_loading_rtklib(vec3(), integer(), integer(), integer(), number(), [[number()]], [[number()]]) ::
          {:ok, vec3()} | {:error, term()}
  def ocean_tide_loading_rtklib(station_ecef_m, year, month, day, fhr, amplitude_m, phase_deg) do
    with {:ok, {x, y, z}} <- public_vec3(station_ecef_m, :station_ecef_m),
         {:ok, amplitude_m} <- public_matrix(amplitude_m, :amplitude_m),
         {:ok, phase_deg} <- public_matrix(phase_deg, :phase_deg) do
      case NIF.ocean_tide_loading_rtklib(
             x,
             y,
             z,
             year,
             month,
             day,
             fhr / 1.0,
             amplitude_m,
             phase_deg
           ) do
        {:ok, displacement} -> {:ok, displacement}
        {:error, fields} -> {:error, {:station_tide, fields}}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ocean_tide_loading_rtklib)
  end

  @doc """
  Fixed inter-system time offset `to - from`, in seconds, for the atomic scales.

  See `Sidereon.GNSS.Time.timescale_offset/2` for the scale names and the
  epoch-required/unsupported error cases.
  """
  defdelegate timescale_offset(from, to), to: Sidereon.GNSS.Time

  @doc """
  Leap-aware inter-system time offset `to - from`, in seconds, at `utc_jd`.

  See `Sidereon.GNSS.Time.timescale_offset_at/3`.
  """
  defdelegate timescale_offset_at(from, to, utc_jd), to: Sidereon.GNSS.Time

  defdelegate try_find_leap_seconds(jd_utc), to: Sidereon.GNSS.Time
  defdelegate utc_to_tai_jd(utc), to: Sidereon.GNSS.Time
  defdelegate tai_to_utc_jd(tai), to: Sidereon.GNSS.Time

  @doc """
  Convert a TEME state vector to GCRS (Geocentric Celestial Reference System).

  Set `skyfield_compat: true` to reproduce the committed Skyfield oracle
  vectors used by the validation suite. The default is sidereon's native
  path.

  ## Example

      gcrs = Sidereon.teme_to_gcrs(teme, datetime)
      gcrs = Sidereon.teme_to_gcrs(teme, datetime, skyfield_compat: true)
  """
  @spec teme_to_gcrs(Sidereon.TemeState.t() | gcrs_state(), DateTime.t() | tuple(), keyword()) ::
          gcrs_state()
  def teme_to_gcrs(teme_state, datetime, opts \\ []) do
    Sidereon.Coordinates.teme_to_gcrs(teme_state, datetime, opts)
  end

  @doc """
  Compute geodetic coordinates (lat/lon/alt) for a satellite at a given time.

  Propagates the TLE, transforms TEME -> GCRS -> ITRS, and converts to WGS84.

  Returns `{:ok, %{latitude: deg, longitude: deg, altitude_km: km}}`.

  ## Example

      {:ok, tle} = Sidereon.parse_tle(line1, line2)
      {:ok, geo} = Sidereon.geodetic(tle, datetime)
      geo.latitude  # => 51.23
  """
  @spec geodetic(Sidereon.Elements.t(), DateTime.t()) ::
          {:ok, Sidereon.Geodetic.t()} | {:error, term()}
  def geodetic(%Sidereon.Elements{} = tle, %DateTime{} = datetime) do
    with {:ok, teme} <- Sidereon.SGP4.propagate(tle, datetime) do
      gcrs = Sidereon.Coordinates.teme_to_gcrs(teme, datetime)
      itrs = Sidereon.Coordinates.gcrs_to_itrs(gcrs, datetime)
      {:ok, Sidereon.Coordinates.to_geodetic(itrs)}
    end
  end

  @doc """
  Compute the ground track (sub-satellite points) for a satellite over a list
  of times.

  For each datetime the satellite is propagated and reduced through
  TEME -> GCRS -> ITRS -> WGS84 geodetic, yielding the point on the ellipsoid
  directly beneath the satellite. This is the batch companion to
  `Sidereon.geodetic/2`.

  ## Options

    * `:opsmode` - SGP4 operation mode, `:improved` (default) or `:afspc`. The
      satellite is built with this opsmode, so the track is consistent with
      `Sidereon.geodetic/2` and `Sidereon.predict_passes/5` under the same
      opsmode.

  Returns `{:ok, [%Sidereon.Geodetic{}]}` (one per datetime, in order) or
  `{:error, reason}`.

  ## Example

      now = DateTime.utc_now()
      times = for s <- 0..600//60, do: DateTime.add(now, s, :second)
      {:ok, track} = Sidereon.ground_track(tle, times)
      hd(track).latitude  # => 12.34
  """
  @spec ground_track(Sidereon.Elements.t(), [DateTime.t()], keyword()) ::
          {:ok, [Sidereon.Geodetic.t()]} | {:error, term()}
  @option_keys [:opsmode]
  def ground_track(%Sidereon.Elements{} = tle, datetimes, opts \\ []) when is_list(datetimes) do
    with {:ok, points, _degraded} <- ground_track_points(tle, datetimes, opts), do: {:ok, points}
  end

  @doc """
  The ground track of `ground_track/3` with a stated rule for times outside the UT1 table.

  Takes the options of `ground_track/3` and `:validity`: `:strict` (default) refuses the
  track if a time lies outside the table, with
  `{:error, {:frame_transform, {:ut1_outside_coverage, side}}}`, and `:permissive` uses the
  long-term UT1 there.

  Returns `{:ok, %{ground_track: [%Sidereon.Geodetic{}], degraded: side}}`, where `side` is
  `:before_coverage` or `:after_coverage` for the first time outside the table, and `nil`
  if there is none.
  """
  @spec ground_track_with_validity(Sidereon.Elements.t(), [DateTime.t()], keyword()) ::
          {:ok, %{ground_track: [Sidereon.Geodetic.t()], degraded: nil | :before_coverage | :after_coverage}}
          | {:error, term()}
  @option_keys [:opsmode, :validity]
  def ground_track_with_validity(%Sidereon.Elements{} = tle, datetimes, opts \\ []) when is_list(datetimes) do
    with {:ok, points, degraded} <- ground_track_points(tle, datetimes, opts),
         do: {:ok, %{ground_track: points, degraded: degraded}}
  end

  defp ground_track_points(tle, datetimes, opts) do
    validity = Keyword.get(opts, :validity, Sidereon.CoreDefaults.get(:time_tables, :validity))

    with {:ok, opsmode} <- validate_opsmode(Sidereon.SGP4.opsmode_option(opts)),
         true <- validity in [:strict, :permissive] || {:error, {:invalid_option, :validity}},
         {:ok, datetimes} <- validate_datetimes(datetimes),
         {:ok, elements_map} <- Sidereon.SGP4.to_nif_elements_map(tle),
         {:ok, points, degraded} <- ground_track_nif(elements_map, datetimes, opsmode, validity) do
      points =
        Enum.map(points, fn {lat, lon, alt} ->
          %Sidereon.Geodetic{latitude: lat, longitude: lon, altitude_km: alt}
        end)

      {:ok, points, degraded}
    end
  end

  # Validate every entry up front so a non-`DateTime` element returns a tidy
  # `{:error, {:invalid_field, :datetimes, value}}` instead of raising a
  # `FunctionClauseError` from `UtcDateTime.to_nif_tuple/1` before the NIF rescue runs.
  defp validate_datetimes(datetimes) do
    Enum.reduce_while(datetimes, {:ok, datetimes}, fn
      %DateTime{}, acc -> {:cont, acc}
      value, _acc -> {:halt, {:error, {:invalid_field, :datetimes, value}}}
    end)
  end

  defp ground_track_nif(elements_map, datetimes, opsmode, validity) do
    tuples = Enum.map(datetimes, &UtcDateTime.to_nif_tuple/1)
    Sidereon.NIF.ground_track(elements_map, tuples, opsmode, Atom.to_string(validity))
  rescue
    e in ErlangError -> {:error, {:nif_error, Exception.message(e)}}
  end

  defp public_vec3({x, y, z}, _name) when is_number(x) and is_number(y) and is_number(z),
    do: {:ok, {x / 1.0, y / 1.0, z / 1.0}}

  defp public_vec3([x, y, z], _name) when is_number(x) and is_number(y) and is_number(z),
    do: {:ok, {x / 1.0, y / 1.0, z / 1.0}}

  defp public_vec3(_value, name), do: {:error, {:invalid_vector, name}}

  defp public_matrix(rows, name) when is_list(rows) do
    if Enum.all?(rows, fn row -> is_list(row) and Enum.all?(row, &is_number/1) end) do
      {:ok, Enum.map(rows, fn row -> Enum.map(row, &(&1 / 1.0)) end)}
    else
      {:error, {:invalid_matrix, name}}
    end
  end

  defp public_matrix(_rows, name), do: {:error, {:invalid_matrix, name}}

  @doc """
  Check whether a satellite is in Earth's shadow (eclipse) at a given time.

  Propagates the TLE, transforms to GCRS, fetches the Sun position from the
  ephemeris, and returns the eclipse status.

  Returns `{:ok, :sunlit | :penumbra | :umbra}` or `{:error, reason}`.

  ## Example

      {:ok, eph} = Sidereon.Ephemeris.load("de421.bsp")
      {:ok, status} = Sidereon.eclipse(tle, datetime, eph)
  """
  @spec eclipse(Sidereon.Elements.t(), DateTime.t(), Sidereon.Ephemeris.t()) ::
          {:ok, :sunlit | :penumbra | :umbra} | {:error, term()}
  defdelegate eclipse(tle, datetime, ephemeris), to: Sidereon.Eclipse, as: :check

  @doc """
  Compute the look angle (azimuth/elevation/range) from a ground station
  to a satellite at a given time.

  The station is a map: `%{latitude: deg, longitude: deg, altitude_m: meters}`.

  Returns `{:ok, %{azimuth: deg, elevation: deg, range_km: km}}`.

  ## Options

    * `:opsmode` - SGP4 operation mode, `:improved` (default) or `:afspc`. The
      satellite is built with this opsmode, so the look angle is consistent with
      `Sidereon.predict_passes/5` run under the same opsmode.

  ## Example

      station = %{latitude: 40.0, longitude: -74.0, altitude_m: 0.0}
      {:ok, look} = Sidereon.look_angle(tle, datetime, station)
      look.elevation  # => 25.7
  """
  @spec look_angle(Sidereon.Elements.t(), DateTime.t(), ground_station(), keyword()) ::
          {:ok, Sidereon.LookAngle.t()} | {:error, term()}
  @option_keys [:opsmode]
  def look_angle(%Sidereon.Elements{} = tle, %DateTime{} = datetime, station, opts \\ []) do
    datetime_tuple = UtcDateTime.to_nif_tuple(datetime)

    with {:ok, opsmode} <- validate_opsmode(Sidereon.SGP4.opsmode_option(opts)),
         {:ok, elements_map} <- Sidereon.SGP4.to_nif_elements_map(tle),
         {:ok, {azimuth, elevation, range_km}} <-
           Sidereon.NIF.tle_look_angle(
             elements_map,
             station.latitude,
             station.longitude,
             station.altitude_m,
             datetime_tuple,
             opsmode
           ) do
      {:ok, %Sidereon.LookAngle{azimuth: azimuth, elevation: elevation, range_km: range_km}}
    end
  end

  defp validate_opsmode(opsmode) when opsmode in [:afspc, :improved], do: {:ok, opsmode}
  defp validate_opsmode(opsmode), do: {:error, {:invalid_option, {:opsmode, opsmode}}}

  @doc """
  Compute Doppler shift for a satellite-ground link.

  Propagates the TLE, transforms to GCRS, and computes the range rate and
  Doppler shift at the given carrier frequency.

  The station is a map: `%{latitude: deg, longitude: deg, altitude_m: meters}`.

  Returns `{:ok, %{range_rate_km_s: float, doppler_hz: float, doppler_ratio: float}}`.

  ## Example

      station = %{latitude: 40.0, longitude: -74.0, altitude_m: 0.0}
      {:ok, d} = Sidereon.doppler(tle, datetime, station, 437.0e6)
      d.doppler_hz  # => ~10_000.0
  """
  @spec doppler(Sidereon.Elements.t(), DateTime.t(), ground_station(), number()) ::
          {:ok,
           %{
             range_rate_km_s: float(),
             doppler_hz: float(),
             doppler_ratio: float()
           }}
          | {:error, term()}
  def doppler(%Sidereon.Elements{} = tle, %DateTime{} = datetime, station, frequency_hz) do
    with {:ok, teme} <- Sidereon.SGP4.propagate(tle, datetime) do
      gcrs = Sidereon.Coordinates.teme_to_gcrs(teme, datetime)
      {:ok, Sidereon.Doppler.shift(gcrs, datetime, station, frequency_hz)}
    end
  end
end

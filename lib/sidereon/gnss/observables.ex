defmodule Sidereon.GNSS.Observables do
  @moduledoc """
  Predict the GNSS observables a receiver at a known ECEF position would see for
  a satellite, from any ephemeris source (`t:Sidereon.GNSS.EphemerisSource.t/0`).

  This is the forward model behind the question "is this measurement physically
  plausible?": given a receiver position, a satellite, and a receive epoch, it
  computes the geometric range, the line-of-sight range rate, the Doppler shift,
  the topocentric azimuth/elevation, the satellite clock offset, and the signal
  transmit time. The Rust core evaluates the ephemeris source and applies standard textbook GNSS geometry; this module keeps only the
  Elixir API shape and result mapping. It never solves the inverse
  (positioning) problem. An `Sidereon.GNSS.EphemerisSource.Function` runs in the
  calling process, one call after the other.

  ## Algorithm (standard GNSS geometry)

  * **Light-time / transmit-time correction.** The signal seen at the receive
    epoch `t_rx` left the satellite earlier, at
    `t_tx = t_rx - |r_sat(t_tx) - r_rx| / c`. This is solved by fixed-point
    iteration starting from `t_tx = t_rx`; a couple of iterations converge to
    sub-millimetre level for a coarse receiver position. The satellite state is
    evaluated at the fractional epoch `t_tx`. Broadcast sources use the
    record selected at reception throughout the iteration.

  * **Sagnac / Earth-rotation correction.** During the travel time `tau` the
    Earth-fixed (ECEF) frame rotates by `omega_e * tau`. The satellite position
    computed in the ECEF frame at `t_tx` is rotated about the Z axis by
    `Rz(omega_e * tau)` into the receive-epoch ECEF frame before differencing,
    with `omega_e = 7.2921151467e-5 rad/s`. This is the Sagnac (Earth-rotation)
    correction.

  * **Geometric range** is `|r_sat_rot - r_rx|` in metres, and the
    line-of-sight unit vector points from the receiver to the satellite.

  * **Range rate.** Satellite velocity uses the difference between positions
    at `t_tx` and 1 ms later divided by 1 ms, following RTKLIB `ephpos`
    for broadcast sources and `peph2pos` for SP3. For a static
    receiver (`v_rx = 0`) the range rate is the LOS projection
    `los . (v_sat - v_rx)`, which equals `d(range)/dt`.

  * **Doppler.** `doppler_hz = -range_rate * f / c` with `c = 299792458 m/s` and the
    carrier `f` of `:carrier_hz`. No carrier is assumed: without one `doppler_hz` is
    `nil`. `Sidereon.GNSS.Frequencies` has the carriers of the systems.

  ## Sign conventions

  ## Satellite clock terms

  `sat_clock_s` is the clock the source states at `t_tx`. A broadcast clock is
  the one RTKLIB `satposs` returns: the clock polynomial and the relativistic
  term, without the broadcast group delay. Two further terms describe what a
  single-frequency positioning model does with that clock, as
  `Sidereon.GNSS.Positioning.solve/4` applies them:

    * `sat_clock_relativity_s` - the relativistic term `-2 r·v / c²` a model
      adds to a product clock (SP3), as RTKLIB `peph2pos` forms it for
      positioning; `:not_applicable` for a clock that carries its own term
      (broadcast), and `:unavailable` where the term cannot be formed, within
      1 ms of the end of the product's coverage.
    * `single_frequency_group_delay_s` - the broadcast group delay (GPS and
      QZSS TGD, Galileo BGD, BeiDou TGD1) a model subtracts from the clock for
      a single-frequency pseudorange, as RTKLIB `prange` does; `nil` for a
      precise clock.

  `range_rate_m_s` is the time derivative of the geometric range: it is
  **negative when the satellite is approaching** (range decreasing) and positive
  when receding. The Doppler shift is the negative of the (scaled) range rate, so
  an **approaching satellite gives a positive Doppler** and a receding satellite
  a negative one.

  ## Result map

      %{
        geometric_range_m: float(),    # metres
        range_rate_m_s:    float(),    # d(range)/dt; negative = approaching
        doppler_hz:        float() | nil,  # = -range_rate * carrier / c; nil without a carrier
        sat_clock_s:       float() | nil,  # source clock offset at transmit time
        sat_clock_relativity_s: float() | :not_applicable | :unavailable,
        single_frequency_group_delay_s: float() | nil,
        elevation_deg:     float(),    # topocentric elevation
        azimuth_deg:       float(),    # topocentric azimuth, [0, 360)
        transmit_time:     NaiveDateTime.t(),  # t_tx
        los_unit:          {float(), float(), float()},  # receiver -> satellite, ECEF unit
        sat_pos_ecef_m:    {float(), float(), float()},  # Sagnac-rotated sat position
        sat_velocity_m_s:  {float(), float(), float()}   # Sagnac-rotated sat velocity
      }
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.Constants, as: SidereonConstants
  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Core.Types
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.Ionosphere.SlantPolicy
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.PreciseEphemeris.StateBatch
  alias Sidereon.GNSS.Time
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.NifCallback
  alias Sidereon.UtcDateTime
  alias Sidereon.Validation.{Numbers, Options, Terms}
  alias Sidereon.Validation.OptionKeys

  require Sidereon.NifCallback

  @predict_keys [:carrier_hz, :extrapolate, :light_time, :sagnac]
  @emission_media_batch_keys [
    :carrier_hz,
    :extrapolate,
    :ionosphere,
    :mapping,
    :min_elevation_deg,
    :pressure_hpa,
    :relative_humidity,
    :temperature_k,
    :troposphere
  ]

  @type vec3 :: {float(), float(), float()}

  @type observables :: %{
          geometric_range_m: float(),
          range_rate_m_s: float(),
          doppler_hz: float() | nil,
          sat_clock_s: float() | nil,
          sat_clock_relativity_s: float() | :not_applicable | :unavailable,
          single_frequency_group_delay_s: float() | nil,
          elevation_deg: float(),
          azimuth_deg: float(),
          transmit_time: NaiveDateTime.t(),
          los_unit: vec3(),
          sat_pos_ecef_m: vec3(),
          sat_velocity_m_s: vec3()
        }

  @type media_corrections :: %{
          troposphere_m: float(),
          ionosphere_m: float(),
          total_m: float()
        }

  @type media_observables :: %{
          prediction: observables(),
          range_m: float(),
          media: media_corrections()
        }

  @typedoc "Structured error detail returned by the additive detailed prediction API."
  @type ionex_missing_nodes_detail :: %{
          map_number: non_neg_integer(),
          lat_index: non_neg_integer(),
          lon_index: non_neg_integer(),
          lon_index_next: non_neg_integer(),
          missing: [boolean()]
        }

  @typedoc """
  Structured core causes. `mapping_function_declaration` is `Absent` or
  `Declared`; `mapping_function_kind` is `NoMapping`, `CosZ`, `QFactor`, or
  `Other` when declared, and `nil` when absent.
  """
  @type core_cause_detail :: %{
          family: String.t(),
          kind: String.t(),
          message: String.t(),
          satellite: String.t() | nil,
          nodes: non_neg_integer() | nil,
          required: non_neg_integer() | nil,
          input_message: String.t() | nil,
          coverage_reason: String.t() | nil,
          earlier_missing_nodes: ionex_missing_nodes_detail() | nil,
          later_missing_nodes: ionex_missing_nodes_detail() | nil,
          refusal_kind: String.t() | nil,
          map_number: non_neg_integer() | nil,
          latitude_index: non_neg_integer() | nil,
          longitude_index: non_neg_integer() | nil,
          mapping_function_declaration: String.t() | nil,
          mapping_function_kind: String.t() | nil,
          mapping_function_code: String.t() | nil
        }

  @type elixir_input_cause_detail :: %{
          family: String.t(),
          kind: String.t(),
          message: String.t(),
          raw: term()
        }

  @type prediction_error ::
          %{
            family: String.t(),
            kind: String.t(),
            message: String.t(),
            field: String.t() | nil,
            reason: term() | nil,
            input_kind: String.t() | nil,
            cause: core_cause_detail() | elixir_input_cause_detail() | nil
          }
          | {:invalid_option, atom()}

  @doc """
  Predict the observables for `satellite_id` seen from `receiver_ecef` at `epoch`.

  `receiver_ecef` is the static receiver position in ITRF/ECEF metres, given as
  `{x_m, y_m, z_m}` or `%{x_m: _, y_m: _, z_m: _}`. `epoch` is the receive epoch,
  a `NaiveDateTime` (interpreted in the ephemeris source's own time scale).

  ## Options

    * `:carrier_hz` - carrier frequency for the Doppler. Without it `doppler_hz` is
      `nil`.
    * `:light_time` - apply the light-time / transmit-time correction, default
      `true`. When `false`, the satellite is evaluated at `epoch`.
    * `:sagnac` - apply the Sagnac / Earth-rotation correction, default `true`.
    * `:extrapolate` - predict from an extrapolated state of a precise source, default
      `false`: a prediction whose reception and transmission epochs both lie
      outside the records of the satellite is `{:error, :outside_coverage}`.
      Extrapolation reaches 900 s, with errors of up to decimetres.

  Returns `{:ok, observables}`, `{:error, :invalid_receiver}` for a malformed
  receiver position, or propagates any ephemeris position error (e.g. an unknown
  satellite or a malformed satellite token) verbatim as
  `{:error, reason}`. Never raises.
  """
  @spec predict(EphemerisSource.t(), String.t(), vec3() | map(), NaiveDateTime.t(), keyword()) ::
          {:ok, observables()} | {:error, term()}
  @option_keys @predict_keys
  def predict(source, satellite_id, receiver_ecef, epoch, opts \\ [])

  def predict(source, satellite_id, receiver_ecef, %NaiveDateTime{} = epoch, opts) when is_binary(satellite_id) do
    do_predict(source, satellite_id, receiver_ecef, epoch, opts, false)
  end

  @doc """
  Predict observables and retain the structured cause of native prediction errors.

  The result uses the same success map as `predict/5`; failures from the core
  include the observable field and validation category or a nested core error
  detail map. The existing `predict/5` return values are unchanged.
  """
  @spec predict_detailed(EphemerisSource.t(), String.t(), vec3() | map(), NaiveDateTime.t(), keyword()) ::
          {:ok, observables()} | {:error, prediction_error()}
  @option_keys @predict_keys
  def predict_detailed(source, satellite_id, receiver_ecef, epoch, opts \\ [])

  def predict_detailed(source, satellite_id, receiver_ecef, %NaiveDateTime{} = epoch, opts)
      when is_binary(satellite_id) do
    source |> do_predict(satellite_id, receiver_ecef, epoch, opts, true) |> detailed_error()
  end

  defp do_predict(source, satellite_id, receiver_ecef, epoch, opts, detailed?) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, request} <- request(satellite_id, receiver_ecef, epoch),
         {:ok, settings} <- prediction_settings(opts, detailed?),
         {:ok, raw} <- NifCallback.call(NIF.observables_predict(source, request, settings)) do
      {:ok, to_observables_map(raw, epoch)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :observables_predict)
  end

  # `{system_letter, prn, receiver, t_rx_j2000_s}` for the native calls.
  defp request(satellite_id, receiver_ecef, epoch) do
    with {:ok, receiver} <- Types.normalize_ecef(receiver_ecef),
         {:ok, system_letter, prn} <- Types.parse_sat_id(satellite_id),
         {:ok, t_rx_j2000_s} <- Time.epoch_to_j2000_seconds_fractional(epoch),
         do: {:ok, {system_letter, prn, receiver, t_rx_j2000_s}}
  end

  defp prediction_settings(opts, detailed?) do
    flags = Map.new([:light_time, :sagnac, :extrapolate], &{&1, CoreDefaults.get(:predict, &1)})

    with {:ok, carrier_hz} <- carrier(opts),
         {:ok, flags} <- flags(opts, flags) do
      {:ok, Map.merge(flags, %{carrier_hz: carrier_hz, detailed: detailed?})}
    end
  end

  # No carrier is assumed, since that of a signal depends on its system and band.
  defp carrier(opts) do
    Numbers.optional_finite_float(Keyword.get(opts, :carrier_hz),
      on_error: fn _ -> {:invalid_option, :carrier_hz} end
    )
  end

  defp flags(opts, defaults) do
    Enum.reduce_while(defaults, {:ok, %{}}, fn {key, default}, {:ok, flags} ->
      case Terms.boolean(Keyword.get(opts, key, default), fn _ -> {:invalid_option, key} end) do
        {:ok, flag} -> {:cont, {:ok, Map.put(flags, key, flag)}}
        error -> {:halt, error}
      end
    end)
  end

  defp detailed_error({:error, %{family: _family, kind: _kind}} = error), do: error
  defp detailed_error({:error, reason}), do: {:error, detailed_input_error(reason)}
  defp detailed_error(result), do: result

  @doc """
  Predict observables for every satellite of the source, seen from `receiver_ecef`.

  Returns a map `satellite_id => {:ok, observables} | {:error, reason}`, so one
  satellite failing (e.g. no estimate at this epoch) does not sink the batch, or
  `{:error, reason}` for a source or an option that is refused.

  ## Options

  Those of `predict/5`, and

    * `:satellites` - the satellites to predict, default all that the source has records
      of. A function of the caller lists none, so they are required for it, else
      `{:error, {:missing_field, :satellites}}`. An empty list is refused.
  """
  @spec predict_all(EphemerisSource.t(), vec3() | map(), NaiveDateTime.t(), keyword()) ::
          %{optional(String.t()) => {:ok, observables()} | {:error, term()}} | {:error, term()}
  @option_keys [:satellites | @predict_keys]
  def predict_all(source, receiver_ecef, %NaiveDateTime{} = epoch, opts \\ []) do
    {satellites, opts} = Keyword.pop(opts, :satellites)

    with {:ok, term} <- EphemerisSource.to_nif_term(source),
         {:ok, _settings} <- prediction_settings(opts, false),
         {:ok, satellites} <- satellites(term, satellites) do
      requests = Enum.map(satellites, &{&1, receiver_ecef, epoch})
      satellites |> Enum.zip(predict_batch(source, requests, opts)) |> Map.new()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ephemeris_source_satellites)
  end

  defp satellites(source, nil) do
    case NifCallback.call(NIF.ephemeris_source_satellites(source)) do
      nil -> {:error, {:missing_field, :satellites}}
      satellites -> {:ok, satellites}
    end
  end

  defp satellites(_source, [_ | _] = satellites) do
    if Enum.all?(satellites, &is_binary/1), do: {:ok, satellites}, else: {:error, {:invalid_option, :satellites}}
  end

  defp satellites(_source, _other), do: {:error, {:invalid_option, :satellites}}

  @doc """
  Predict observables for many `{satellite_id, receiver_ecef, epoch}` requests
  against one ephemeris source in a single NIF call.

  Each request is fully independent (its own satellite, receiver, and epoch), so
  one batch can mix many satellites, receivers, and epochs. The result list is
  index-aligned with `requests`: element `i` is `{:ok, observables}` or
  `{:error, reason}` for `requests[i]`, so one bad request does not sink the
  batch.

  ## Options

    * `:carrier_hz`, `:light_time`, `:sagnac`, `:extrapolate` - as for `predict/5`
    * `:parallel` - boolean (default `true`); parallel execution matches serial
      execution bit for bit. SBAS corrections and functions of the caller are
      evaluated by one thread in either case.
  """
  @spec predict_batch(EphemerisSource.t(), [{String.t(), vec3() | map(), NaiveDateTime.t() | DateTime.t()}], keyword()) ::
          [{:ok, observables()} | {:error, term()}]
  def predict_batch(source, requests, opts \\ []) when is_list(requests) do
    do_predict_batch(source, requests, opts, false)
  end

  @doc "Predict a request batch with one structured result per original request."
  @spec predict_batch_detailed(
          EphemerisSource.t(),
          [{String.t(), vec3() | map(), NaiveDateTime.t() | DateTime.t()}],
          keyword()
        ) :: [{:ok, observables()} | {:error, prediction_error()}]
  def predict_batch_detailed(source, requests, opts \\ []) when is_list(requests) do
    do_predict_batch(source, requests, opts, true)
  end

  @doc """
  Predict observables together with neutral-atmosphere (troposphere) and
  ionosphere media delays for one request.

  `source` is any ephemeris source. Returns `{:ok, %{prediction: ...,
  range_m: ..., media: %{troposphere_m: ..., ionosphere_m: ..., total_m: ...}}}`
  or `{:error, reason}`.

  ## Options

    * `:carrier_hz` - carrier frequency in Hz, for the Doppler shift and for the
      ionosphere, which requires it: `{:error, {:missing_field, :carrier_hz}}`
    * `:light_time` - boolean (default `true`)
    * `:sagnac` - boolean (default `true`)
    * `:extrapolate` - predict from an extrapolated state of a precise source, default
      `false`: a prediction whose reception and transmission epochs both lie
      outside the records of the satellite is `{:error, :outside_coverage}`.
      Extrapolation reaches 900 s, with errors of up to decimetres.
    * `:troposphere` - `false` | `nil` (default), `true` (standard met + Niell),
      or keyword list / map with `:pressure_hpa`, `:temperature_k` and
      `:relative_humidity`, all three or none, and `:mapping` (`:niell` default, or
      `{:vmf1, ah, aw}`). Without weather it is the standard atmosphere at sea level
    * `:ionosphere` - `false` | `nil` (default), `{:klobuchar, alpha, beta}`,
      `{:klobuchar, %{alpha: alpha, beta: beta}}`,
      `{:galileo_nequick_g, ai0, ai1, ai2}`,
      `{:galileo_nequick_g, %{ai0: ai0, ai1: ai1, ai2: ai2}}`,
      `{:ionex, handle}`, or `{:ionex_with_policy, handle, policy}`
  """
  @spec predict_with_media(
          EphemerisSource.t(),
          String.t(),
          vec3() | map(),
          NaiveDateTime.t() | DateTime.t(),
          keyword()
        ) :: {:ok, media_observables()} | {:error, term()}
  def predict_with_media(source, satellite_id, receiver_ecef, epoch, opts \\ []) do
    do_predict_with_media(source, satellite_id, receiver_ecef, epoch, opts, false)
  end

  @doc "Detailed sibling of `predict_with_media/5` returning structured core error maps."
  @spec predict_with_media_detailed(
          EphemerisSource.t(),
          String.t(),
          vec3() | map(),
          NaiveDateTime.t() | DateTime.t(),
          keyword()
        ) :: {:ok, media_observables()} | {:error, prediction_error()}
  def predict_with_media_detailed(source, satellite_id, receiver_ecef, epoch, opts \\ []) do
    do_predict_with_media(source, satellite_id, receiver_ecef, epoch, opts, true)
  end

  @doc """
  Predict media-corrected observables for many `{satellite_id, receiver_ecef,
  epoch}` requests against one ephemeris source in a single NIF call.

  Accepts all options of `predict_with_media/5` plus
  `:parallel` (boolean, default `true`). Returns `{:ok, rows}` where `rows` is
  index-aligned with `requests` (`{:ok, media_observables()}` or
  `{:error, reason}` per request), or `{:error, reason}` on invalid call-level
  arguments or options.
  """
  @spec predict_batch_with_media(
          EphemerisSource.t(),
          [{String.t(), vec3() | map(), NaiveDateTime.t() | DateTime.t()}],
          keyword()
        ) :: {:ok, [{:ok, media_observables()} | {:error, term()}]} | {:error, term()}
  def predict_batch_with_media(source, requests, opts \\ []) do
    do_predict_batch_with_media(source, requests, opts, false)
  end

  @doc "Detailed sibling of `predict_batch_with_media/3` returning structured error maps per failed row."
  @spec predict_batch_with_media_detailed(
          EphemerisSource.t(),
          [{String.t(), vec3() | map(), NaiveDateTime.t() | DateTime.t()}],
          keyword()
        ) :: {:ok, [{:ok, media_observables()} | {:error, prediction_error()}]} | {:error, term()}
  def predict_batch_with_media_detailed(source, requests, opts \\ []) do
    do_predict_batch_with_media(source, requests, opts, true)
  end

  # Normalize one batch request into the NIF tuple plus the epoch (kept for the
  # transmit-time reconstruction), or surface the per-request error.
  defp prepare_request({satellite_id, receiver_ecef, epoch}) when is_binary(satellite_id) do
    with {:ok, receiver} <- validate_receiver_finite(receiver_ecef),
         {:ok, naive_epoch} <- normalize_epoch_naive(epoch),
         {:ok, request} <- request(satellite_id, receiver, naive_epoch),
         do: {:ok, {request, naive_epoch}}
  end

  defp prepare_request(_request), do: {:error, :invalid_request}

  # Walk the prepared requests, consuming one core result per valid request so
  # the returned list stays index-aligned with the input.
  defp stitch_batch([], _results), do: []
  defp stitch_batch([{:error, _reason} = err | rest], results), do: [err | stitch_batch(rest, results)]

  defp stitch_batch([{:ok, {_tuple, epoch}} | rest], [result | results]) do
    decoded =
      case result do
        {:ok, raw} -> {:ok, to_observables_map(raw, epoch)}
        {:error, _reason} = err -> err
      end

    [decoded | stitch_batch(rest, results)]
  end

  defp stitch_batch_detailed([], _results), do: []

  defp stitch_batch_detailed([{:error, reason} | rest], results),
    do: [{:error, detailed_input_error(reason)} | stitch_batch_detailed(rest, results)]

  defp stitch_batch_detailed([{:ok, {_tuple, epoch}} | rest], [result | results]) do
    decoded =
      case result do
        {:ok, raw} -> {:ok, to_observables_map(raw, epoch)}
        {:error, %{family: _family, kind: _kind} = detail} -> {:error, detail}
        {:error, reason} -> {:error, detailed_input_error(reason)}
      end

    [decoded | stitch_batch_detailed(rest, results)]
  end

  defp stitch_batch_detailed([{:ok, {_tuple, _epoch}} | rest], []),
    do: [{:error, detailed_input_error(:missing_prediction_result)} | stitch_batch_detailed(rest, [])]

  @type range_request :: {String.t(), vec3() | map(), number()}

  @type range_result :: %{
          geometric_range_m: float(),
          range_m: float(),
          media: media_corrections(),
          sat_clock_s: float() | nil,
          transmit_time_j2000_s: float(),
          sat_pos_ecef_m: vec3()
        }

  @typedoc "One emission-media request, `{satellite_id, emission_epoch_j2000_s}`."
  @type emission_media_request :: {String.t(), number()}

  @typedoc "Index-aligned emission-state and media-delay arrays."
  @type emission_media_batch :: %{
          positions_ecef_m: [vec3() | nil],
          clocks_s: [float() | nil],
          ionosphere_slant_delays_m: [float() | nil],
          troposphere_delays_m: [float() | nil],
          statuses: [:valid | :gap | :below_elevation_cutoff | :error],
          element_errors: [term() | nil]
        }

  @type detailed_emission_media_batch :: %{
          positions_ecef_m: [vec3() | nil],
          clocks_s: [float() | nil],
          ionosphere_slant_delays_m: [float() | nil],
          troposphere_delays_m: [float() | nil],
          statuses: [:valid | :gap | :below_elevation_cutoff | :error],
          element_errors: [prediction_error() | nil]
        }

  @doc """
  Predict ranges for many `{satellite_id, receiver_ecef, t_rx_j2000_s}` requests
  against one ephemeris source in a single NIF call.

  `source` is any ephemeris source. Each request
  carries its own satellite token, static receiver ECEF position
  (`{x_m, y_m, z_m}` or `%{x_m: _, y_m: _, z_m: _}`), and receive epoch as
  **seconds since J2000 in the source's own time scale**.

  This is the transmit-time geometry a range-only consumer needs, without the
  Doppler / topocentric fields of `predict/5`. On success returns
  `{:ok, results}` where each result is a map:

      %{
        geometric_range_m:      float(),         # metres, after light-time + Sagnac
        range_m:                float(),         # with the media delays that are stated
        media:                  %{troposphere_m: float(), ionosphere_m: float(), total_m: float()},
        sat_clock_s:            float() | nil,   # satellite clock at transmit time
        transmit_time_j2000_s:  float(),         # transmit epoch, seconds since J2000
        sat_pos_ecef_m:         {float(), float(), float()}  # Sagnac-transported sat position
      }

  The core range batch aborts on the first failing request, so a malformed
  request or an ephemeris error (unknown satellite, epoch out of coverage)
  returns `{:error, reason}` for the whole call. Never raises.

  ## Options

    * `:light_time` - apply the light-time / transmit-time correction, default
      `true`. When `false`, the satellite is evaluated at the receive epoch.
    * `:sagnac` - apply the Sagnac / Earth-rotation correction, default `true`.
    * `:extrapolate` - as for `predict/5`, default `false`.
    * `:troposphere`, `:ionosphere` - the delays that `range_m` holds, as for
      `predict_with_media/5`, default none: `range_m` is then `geometric_range_m`.
    * `:carrier_hz` - the carrier for the ionosphere, required with it and refused
      without it.
  """
  @spec predict_ranges(
          EphemerisSource.t(),
          [range_request()],
          keyword()
        ) ::
          {:ok, [range_result()]} | {:error, term()}
  @option_keys [:ionosphere, :troposphere | @predict_keys]
  def predict_ranges(source, requests, opts \\ []) when is_list(requests) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, settings} <- prediction_settings(opts, false),
         {:ok, troposphere, ionosphere} <- media_terms(opts),
         :ok <- if(ionosphere, do: :ok, else: OptionKeys.needs(opts, [:carrier_hz], :ionosphere)),
         {:ok, requests} <- prepare_range_requests(requests),
         {:ok, rows} <-
           NifCallback.call(NIF.observables_predict_ranges(source, requests, settings, troposphere, ionosphere)) do
      {:ok, Enum.map(rows, &to_range_map/1)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :observables_predict_ranges)
  end

  @typedoc """
  The state of a satellite at the transmission of a signal. `transmit_position_ecef_m` is
  in the Earth-fixed frame of the transmission, `position_ecef_m` and `velocity_m_s` in that
  of the reception where the Sagnac correction rotates them.
  """
  @type transmit_state :: %{
          transmit_time_j2000_s: float(),
          signal_flight_time_s: float(),
          transmit_offset_us: integer(),
          clock_s: float() | nil,
          geometric_range_m: float(),
          transmit_position_ecef_m: vec3(),
          position_ecef_m: vec3(),
          velocity_m_s: vec3(),
          los_unit: vec3()
        }

  @doc """
  The state of `satellite_id` at the transmission of the signal that a receiver at
  `receiver_ecef` receives at `epoch`.

  This is what `predict/5` computes its values from: the light time is iterated, and the
  position and the velocity are rotated into the Earth-fixed frame of the reception.
  `epoch` is a `NaiveDateTime` in the time scale of the source. For a satellite with a
  measured pseudorange see `pseudorange_transmit_state/6`.

  ## Options

    * `:light_time`, `:sagnac`, `:extrapolate` - as for `predict/5`.
  """
  @spec transmit_state(EphemerisSource.t(), String.t(), vec3() | map(), NaiveDateTime.t(), keyword()) ::
          {:ok, transmit_state()} | {:error, term()}
  @option_keys [:extrapolate, :light_time, :sagnac]
  def transmit_state(source, satellite_id, receiver_ecef, %NaiveDateTime{} = epoch, opts \\ [])
      when is_binary(satellite_id) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, request} <- request(satellite_id, receiver_ecef, epoch),
         {:ok, settings} <- prediction_settings(opts, false),
         {:ok, raw} <- NifCallback.call(NIF.observables_transmit_state(source, request, settings)) do
      {:ok, to_transmit_state(raw)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :observables_transmit_state)
  end

  @doc """
  The state of `satellite_id` at the transmission epoch of its pseudorange
  `pseudorange_m`, time-tagged `epoch` by a receiver at `receiver_ecef`.

  The epoch and the range are those of `pseudorange_transmit_geometry/6`: the position
  and the velocity are in the Earth-fixed frame of the transmission and not rotated, so
  `position_ecef_m` equals `transmit_position_ecef_m`, and the range holds the Sagnac term.
  `signal_flight_time_s` holds the clock offsets of the receiver and the satellite.

  ## Options

    * `:sagnac`, `:extrapolate` - as for `pseudorange_transmit_geometry/6`.
  """
  @spec pseudorange_transmit_state(
          EphemerisSource.t(),
          String.t(),
          vec3() | map(),
          NaiveDateTime.t(),
          number(),
          keyword()
        ) :: {:ok, transmit_state()} | {:error, term()}
  @option_keys [:extrapolate, :sagnac]
  def pseudorange_transmit_state(source, satellite_id, receiver_ecef, epoch, pseudorange_m, opts \\ [])

  def pseudorange_transmit_state(source, satellite_id, receiver_ecef, %NaiveDateTime{} = epoch, pseudorange_m, opts)
      when is_binary(satellite_id) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, request} <- request(satellite_id, receiver_ecef, epoch),
         {:ok, pseudorange_m} <- Numbers.finite_float(pseudorange_m, on_error: fn _ -> :invalid_pseudorange end),
         {:ok, settings} <- prediction_settings(opts, false),
         {:ok, raw} <-
           NifCallback.call(NIF.observables_pseudorange_transmit_state(source, request, pseudorange_m, settings)) do
      {:ok, to_transmit_state(raw)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :observables_pseudorange_transmit_state)
  end

  defp to_transmit_state({{t_tx, flight_time, offset_us, clock, range}, transmit_position, position, velocity, los}) do
    %{
      transmit_time_j2000_s: t_tx,
      signal_flight_time_s: flight_time,
      transmit_offset_us: offset_us,
      clock_s: clock,
      geometric_range_m: range,
      transmit_position_ecef_m: transmit_position,
      position_ecef_m: position,
      velocity_m_s: velocity,
      los_unit: los
    }
  end

  @doc """
  The states of satellites at given epochs, without a receiver.

  `epochs_j2000_s` is a list with one epoch for each satellite, or one number for all of
  them, in seconds since J2000 of the time scale of the source. The returned
  `Sidereon.GNSS.PreciseEphemeris.StateBatch` has one entry for each satellite, so one
  without a state does not sink the batch.

  ## Options

    * `:extrapolate` - evaluate an epoch outside the records that a precise source has of
      the satellite, up to 900 s, default `false`: the entry is a gap.
  """
  @spec states(EphemerisSource.t(), [String.t()], [number()] | number(), keyword()) ::
          {:ok, StateBatch.t()} | {:error, term()}
  @option_keys [:extrapolate]
  def states(source, satellites, epochs_j2000_s, opts \\ [])

  def states(source, satellites, epoch_j2000_s, opts) when is_list(satellites) and is_number(epoch_j2000_s),
    do: Interpolant.states_at_shared_j2000_s(source, satellites, epoch_j2000_s, opts)

  def states(source, satellites, epochs_j2000_s, opts) when is_list(satellites) and is_list(epochs_j2000_s),
    do: Interpolant.states_at_j2000_s(source, satellites, epochs_j2000_s, opts)

  @doc """
  The troposphere and ionosphere delays of a signal from a direction, in metres.

  `receiver` is `{latitude_rad, longitude_rad, height_m}` on the WGS 84 ellipsoid,
  `direction` is `{azimuth_rad, elevation_rad}` and `epoch` the `NaiveDateTime` of the
  reception. This is the correction of `predict_with_media/5` without a satellite.

  ## Options

    * `:troposphere`, `:ionosphere` - as for `predict_with_media/5`. At least one of them
      is stated, else `{:error, {:missing_field, :troposphere}}`; a delay that is not
      stated is `0.0`.
    * `:carrier_hz` - the carrier for the ionosphere, required with it and refused
      without it.
  """
  @spec media_corrections(
          {number(), number(), number()},
          {number(), number()},
          NaiveDateTime.t(),
          keyword()
        ) :: {:ok, media_corrections()} | {:error, term()}
  @option_keys [:carrier_hz, :ionosphere, :troposphere]
  def media_corrections(receiver, direction, %NaiveDateTime{} = epoch, opts \\ []) do
    with {:ok, receiver} <- Numbers.finite_vec3(receiver, on_error: fn _ -> :invalid_receiver end),
         {:ok, {azimuth, elevation}} <- Numbers.finite_pair(direction, on_error: fn _ -> :invalid_direction end),
         {:ok, t_rx} <- Time.epoch_to_j2000_seconds_fractional(epoch),
         {:ok, carrier_hz} <- carrier(opts),
         {:ok, troposphere, ionosphere} <- media_terms(opts),
         :ok <- if(ionosphere, do: :ok, else: OptionKeys.needs(opts, [:carrier_hz], :ionosphere)),
         :ok <- if(troposphere || ionosphere, do: :ok, else: {:error, {:missing_field, :troposphere}}),
         {:ok, media} <-
           NIF.observables_media_corrections(receiver, elevation, azimuth, t_rx, carrier_hz, troposphere, ionosphere) do
      {:ok, to_media_map(media)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :observables_media_corrections)
  end

  @typedoc """
  The transmit-time geometry of a pseudorange as the positioning models place
  it. See `pseudorange_transmit_geometry/6`.
  """
  @type pseudorange_geometry :: %{
          transmit_time_j2000_s: float(),
          signal_flight_time_s: float(),
          transmit_offset_us: integer(),
          sat_clock_s: float() | nil,
          sat_clock_relativity_s: float() | :not_applicable | :unavailable,
          single_frequency_group_delay_s: float() | nil,
          geometric_range_m: float(),
          elevation_deg: float(),
          azimuth_deg: float(),
          sat_pos_ecef_m: vec3(),
          los_unit: vec3()
        }

  @doc """
  The transmit-time geometry of `satellite_id`'s pseudorange `pseudorange_m`,
  time-tagged `epoch` by a receiver at `receiver_ecef`, placed as SPP, the
  static solve, DGNSS and PPP place it (RTKLIB `satposs`).

  The transmission epoch is `t_rx - P / c` less the satellite clock read there,
  from the record selected at the reception epoch, so the receiver clock offset
  the pseudorange carries places the satellite where the signal left it. The
  geometry is the source's state at that epoch, not rotated: the range is
  `|r_s - r_r|` plus the Sagnac term `ω (x_s y_r - y_s x_r) / c` (RTKLIB
  `geodist`), and the line of sight, elevation and azimuth are those of the
  unrotated vector. `signal_flight_time_s` is `t_rx - t_tx`, which holds both
  clock offsets with the flight time.

  `epoch` is the receiver's time tag, a `NaiveDateTime` in the source's time
  scale, converted to seconds since J2000 as the positioning solves convert
  it. `sat_clock_relativity_s` and `single_frequency_group_delay_s` are the
  terms a single-frequency model applies to `sat_clock_s` at the transmission
  epoch, as in `predict/5`.

  `source` is any ephemeris source. `pseudorange_m` has to be a positive finite distance.

  ## Options

    * `:sagnac` - add the Sagnac term, default `true`.
    * `:extrapolate` - take a satellite state outside the records of a precise
      source, default `false`: `{:error, :outside_coverage}`.
  """
  @spec pseudorange_transmit_geometry(
          EphemerisSource.t(),
          String.t(),
          {number(), number(), number()} | %{x_m: number(), y_m: number(), z_m: number()},
          NaiveDateTime.t(),
          number(),
          keyword()
        ) :: {:ok, pseudorange_geometry()} | {:error, term()}
  @option_keys [:extrapolate, :sagnac]
  def pseudorange_transmit_geometry(source, satellite_id, receiver_ecef, epoch, pseudorange_m, opts \\ [])
      when is_number(pseudorange_m) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, request} <- request(satellite_id, receiver_ecef, epoch),
         {:ok, settings} <- prediction_settings(opts, false),
         {:ok, raw} <-
           NifCallback.call(
             NIF.observables_pseudorange_transmit_geometry(source, request, pseudorange_m / 1.0, settings)
           ) do
      {:ok, to_pseudorange_geometry(raw)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :observables_pseudorange_transmit_geometry)
  end

  defp to_pseudorange_geometry(
         {[
            transmit_time_j2000_s,
            signal_flight_time_s,
            transmit_offset_us,
            sat_clock_s,
            geometric_range_m,
            elevation_deg,
            azimuth_deg,
            sat_clock_relativity,
            single_frequency_group_delay_s
          ], [sat_pos, los]}
       ) do
    %{
      transmit_time_j2000_s: transmit_time_j2000_s,
      signal_flight_time_s: signal_flight_time_s,
      transmit_offset_us: transmit_offset_us,
      sat_clock_s: sat_clock_s,
      sat_clock_relativity_s: sat_clock_relativity,
      single_frequency_group_delay_s: single_frequency_group_delay_s,
      geometric_range_m: geometric_range_m,
      elevation_deg: elevation_deg,
      azimuth_deg: azimuth_deg,
      sat_pos_ecef_m: sat_pos,
      los_unit: los
    }
  end

  defp prepare_range_requests(requests) do
    requests
    |> Enum.reduce_while({:ok, []}, fn request, {:ok, acc} ->
      case prepare_range_request(request) do
        {:ok, tuple} -> {:cont, {:ok, [tuple | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, tuples} -> {:ok, Enum.reverse(tuples)}
      {:error, _} = err -> err
    end
  end

  defp prepare_range_request({satellite_id, receiver_ecef, t_rx_j2000_s})
       when is_binary(satellite_id) and is_number(t_rx_j2000_s) do
    with {:ok, {x, y, z}} <- Types.normalize_ecef(receiver_ecef),
         {:ok, system_letter, prn} <- Types.parse_sat_id(satellite_id) do
      {:ok, {system_letter, prn, {x, y, z}, t_rx_j2000_s * 1.0}}
    end
  end

  defp prepare_range_request(_request), do: {:error, :invalid_request}

  defp to_range_map({{geometric_range_m, sat_clock_s, transmit_time_j2000_s, sat_pos_ecef_m}, range_m, media}) do
    %{
      geometric_range_m: geometric_range_m,
      range_m: range_m,
      media: to_media_map(media),
      sat_clock_s: sat_clock_s,
      transmit_time_j2000_s: transmit_time_j2000_s,
      sat_pos_ecef_m: sat_pos_ecef_m
    }
  end

  @doc """
  Predict emission-epoch satellite states and media delays in one batch call.

  Each request is `{satellite_id, emission_epoch_j2000_s}`, and `source` is any
  ephemeris source. The output is a map of index-aligned arrays:

      %{
        positions_ecef_m: [vec3() | nil],
        clocks_s: [float() | nil],
        ionosphere_slant_delays_m: [float() | nil],
        troposphere_delays_m: [float() | nil],
        statuses: [:valid | :gap | :below_elevation_cutoff | :error],
        element_errors: [term() | nil]
      }

  Options:

    * `:carrier_hz` - carrier frequency for ionospheric group delay, required with
      `:ionosphere`.
    * `:troposphere` - `false`, `nil`, `true`, or a keyword list / map with
      `:pressure_hpa`, `:temperature_k`, `:relative_humidity`, and `:mapping`
      (`:niell` default, or `{:vmf1, ah, aw}`). When `troposphere: true`,
      top-level `:pressure_hpa`, `:temperature_k`, `:relative_humidity`, and
      `:mapping` options are also read. The three surface values are stated together
      or not at all, a part is `{:error, {:missing_field, key}}`; without them it is
      the standard atmosphere at sea level. Without the correction they return
      `{:error, {:option_requires, key, :troposphere}}`, and `:carrier_hz` the
      same for `:ionosphere`, unless the correction is stated as `false`.
    * `:ionosphere` - `nil`, `false`, `{:klobuchar, alpha, beta}`,
      `{:klobuchar, %{alpha: alpha, beta: beta}}`,
      `{:galileo_nequick_g, ai0, ai1, ai2}`,
      `{:galileo_nequick_g, %{ai0: ai0, ai1: ai1, ai2: ai2}}`,
      `{:ionex, handle}`, or `{:ionex_with_policy, handle, policy}`.
    * `:min_elevation_deg` - optional minimum receiver elevation. Rows below
      the cutoff keep state and clock outputs but have nil media delays.
    * `:extrapolate` - evaluate an emission epoch outside the records of its
      satellite, default `false`: the row is a gap.
  """
  @spec emission_media_batch(
          EphemerisSource.t(),
          [emission_media_request()],
          vec3() | map(),
          keyword()
        ) :: {:ok, emission_media_batch()} | {:error, term()}
  @option_keys @emission_media_batch_keys
  def emission_media_batch(source, requests, receiver_ecef, opts \\ []) when is_list(requests) do
    do_emission_media_batch(source, requests, receiver_ecef, opts, false)
  end

  @doc """
  Like `emission_media_batch/4`, with typed cause maps for each failed row in
  `element_errors`. The legacy API keeps its existing error representation.
  """
  @spec emission_media_batch_detailed(
          EphemerisSource.t(),
          [emission_media_request()],
          vec3() | map(),
          keyword()
        ) :: {:ok, detailed_emission_media_batch()} | {:error, term()}
  @option_keys @emission_media_batch_keys
  def emission_media_batch_detailed(source, requests, receiver_ecef, opts \\ []) when is_list(requests) do
    do_emission_media_batch(source, requests, receiver_ecef, opts, true)
  end

  defp do_emission_media_batch(source, requests, receiver_ecef, opts, detailed?) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, requests} <- prepare_emission_requests(requests),
         {:ok, receiver} <- Types.normalize_ecef(receiver_ecef),
         {:ok, settings} <- prediction_settings(opts, detailed?),
         {:ok, troposphere} <- emission_troposphere(Keyword.get(opts, :troposphere, false), opts),
         {:ok, ionosphere} <- ionosphere_term(opts),
         :ok <- if(ionosphere, do: :ok, else: OptionKeys.needs(opts, [:carrier_hz], :ionosphere)),
         {:ok, min_elevation_rad} <- min_elevation_rad(Keyword.get(opts, :min_elevation_deg)),
         {:ok, batch} <-
           NifCallback.call(
             NIF.emission_media_batch(
               source,
               requests,
               receiver,
               settings,
               troposphere,
               ionosphere,
               min_elevation_rad
             )
           ) do
      {:ok, emission_media_map(batch)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :emission_media_batch)
  end

  defp prepare_emission_requests(requests) do
    requests
    |> Enum.reduce_while({:ok, []}, fn request, {:ok, acc} ->
      case prepare_emission_request(request) do
        {:ok, tuple} -> {:cont, {:ok, [tuple | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, tuples} -> {:ok, Enum.reverse(tuples)}
      {:error, _} = err -> err
    end
  end

  defp prepare_emission_request({satellite_id, emission_epoch_j2000_s})
       when is_binary(satellite_id) and is_number(emission_epoch_j2000_s) do
    with {:ok, system_letter, prn} <- Types.parse_sat_id(satellite_id) do
      {:ok, {system_letter, prn, emission_epoch_j2000_s / 1.0}}
    end
  end

  defp prepare_emission_request(_request), do: {:error, :invalid_request}

  defp emission_troposphere_settings, do: [{:mapping, :niell}, :pressure_hpa, :temperature_k, :relative_humidity]

  defp emission_troposphere(false, opts) do
    with :ok <- OptionKeys.needs(opts, emission_troposphere_settings(), :troposphere), do: {:ok, nil}
  end

  defp emission_troposphere(true, opts) do
    emission_met_tuple(opts)
  end

  defp emission_troposphere(tropo_opts, opts)
       when is_list(tropo_opts) or (is_map(tropo_opts) and not is_struct(tropo_opts)) do
    with :ok <- OptionKeys.idle(opts, emission_troposphere_settings()), do: validate_media_troposphere(tropo_opts)
  end

  defp emission_troposphere(_other, _opts), do: {:error, {:invalid_option, :troposphere}}

  defp emission_met_tuple(opts) do
    with {:ok, pressure_hpa} <-
           emission_number(Keyword.get(opts, :pressure_hpa, SidereonConstants.surface_met_pressure_hpa()), :troposphere),
         {:ok, temperature_k} <-
           emission_number(
             Keyword.get(opts, :temperature_k, SidereonConstants.surface_met_temperature_k()),
             :troposphere
           ),
         {:ok, relative_humidity} <-
           emission_number(
             Keyword.get(opts, :relative_humidity, SidereonConstants.surface_met_relative_humidity()),
             :troposphere
           ),
         {:ok, _stated?} <- CoreDefaults.stated_weather(opts),
         {:ok, mapping} <- validate_tropo_mapping(Keyword.get(opts, :mapping, :niell)) do
      {:ok, {pressure_hpa, temperature_k, relative_humidity, mapping}}
    end
  end

  defp min_elevation_rad(nil), do: {:ok, nil}

  defp min_elevation_rad(deg) when is_number(deg), do: {:ok, deg / 1.0 * :math.pi() / 180.0}

  defp min_elevation_rad(_other), do: {:error, {:invalid_option, :min_elevation_deg}}

  defp emission_number(value, _option) when is_number(value), do: {:ok, value / 1.0}
  defp emission_number(_value, option), do: {:error, {:invalid_option, option}}

  defp emission_media_map({positions, clocks, ionosphere_slant_delays, troposphere_delays, statuses, element_errors}) do
    %{
      positions_ecef_m: positions,
      clocks_s: clocks,
      ionosphere_slant_delays_m: ionosphere_slant_delays,
      troposphere_delays_m: troposphere_delays,
      statuses: statuses,
      element_errors: element_errors
    }
  end

  defp detailed_input_error(reason) do
    {kind, message, field, input_kind} =
      case reason do
        :invalid_receiver -> {"INVALID_RECEIVER", "receiver ECEF input is invalid", "receiver_ecef", nil}
        {:bad_sat_id, _value} -> {"BAD_SATELLITE_ID", "satellite identifier is invalid", "satellite_id", nil}
        :outside_coverage -> {"OUTSIDE_COVERAGE", "epoch is outside source coverage", "epoch", nil}
        other -> {"INPUT_ERROR", inspect(other), nil, nil}
      end

    %{
      family: "ElixirInputError",
      kind: kind,
      message: message,
      field: field,
      reason: reason,
      input_kind: input_kind,
      cause: %{family: "ElixirInputError", kind: kind, message: message, raw: reason}
    }
  end

  defp to_observables_map(
         {[
            range,
            range_rate,
            doppler_hz,
            sat_clock_s,
            elevation_deg,
            azimuth_deg,
            transmit_offset_us,
            _transmit_time_j2000_s,
            sat_clock_relativity,
            single_frequency_group_delay_s
          ], [los, sat_pos, sat_velocity]},
         epoch
       ) do
    transmit_time =
      if transmit_offset_us == 0 do
        epoch
      else
        NaiveDateTime.add(epoch, -transmit_offset_us, :microsecond)
      end

    %{
      geometric_range_m: range,
      range_rate_m_s: range_rate,
      doppler_hz: doppler_hz,
      sat_clock_s: sat_clock_s,
      sat_clock_relativity_s: sat_clock_relativity,
      single_frequency_group_delay_s: single_frequency_group_delay_s,
      elevation_deg: elevation_deg,
      azimuth_deg: azimuth_deg,
      transmit_time: transmit_time,
      los_unit: los,
      sat_pos_ecef_m: sat_pos,
      sat_velocity_m_s: sat_velocity
    }
  end

  # --- Batch and media prediction helpers ------------------------------------

  defp do_predict_batch(source, requests, opts, detailed?) do
    error = fn error -> if detailed?, do: detailed_error(error), else: error end

    result =
      with {:ok, source} <- EphemerisSource.to_nif_term(source),
           {:ok, settings, parallel?} <- validate_batch_options(opts, detailed?) do
        prepared = Enum.map(requests, &prepare_request/1)
        nif_requests = for {:ok, {request, _epoch}} <- prepared, do: request

        case NifCallback.call(NIF.observables_predict_batch(source, nif_requests, settings, parallel?)) do
          {:ok, results} when detailed? -> {:ok, stitch_batch_detailed(prepared, results)}
          {:ok, results} -> {:ok, stitch_batch(prepared, results)}
          {:error, _} -> {:error, {:invalid_argument, :observables_predict_batch}}
        end
      end

    # A refused source or option is the error of every request.
    case result do
      {:ok, rows} -> rows
      refused -> Enum.map(requests, fn _ -> error.(refused) end)
    end
  rescue
    e in ErlangError ->
      refused = NifCall.error(e, __STACKTRACE__, :observables_predict_batch)
      refused = if detailed?, do: detailed_error(refused), else: refused
      Enum.map(requests, fn _ -> refused end)
  end

  defp do_predict_with_media(source, satellite_id, receiver_ecef, epoch, opts, detailed?) do
    result =
      with {:ok, source} <- EphemerisSource.to_nif_term(source),
           {:ok, satellite_id} <- Terms.binary(satellite_id, fn _ -> {:bad_sat_id, satellite_id} end),
           {:ok, {request, epoch}} <- prepare_request({satellite_id, receiver_ecef, epoch}),
           {:ok, settings, troposphere, ionosphere, _parallel?} <- validate_media_options(opts, false, detailed?),
           {:ok, raw} <-
             NifCallback.call(NIF.observables_predict_with_media(source, request, settings, troposphere, ionosphere)) do
        {:ok, to_media_observables_map(raw, epoch)}
      end

    format_media_error(result, detailed?)
  rescue
    e in ErlangError ->
      format_media_error(NifCall.error(e, __STACKTRACE__, :observables_predict_with_media), detailed?)
  end

  defp do_predict_batch_with_media(source, requests, opts, detailed?) do
    result =
      with {:ok, source} <- EphemerisSource.to_nif_term(source),
           {:ok, requests} <- Terms.list(requests, fn _ -> :invalid_requests end),
           {:ok, settings, troposphere, ionosphere, parallel?} <- validate_media_options(opts, true, detailed?),
           prepared = Enum.map(requests, &prepare_request/1),
           nif_requests = for({:ok, {request, _epoch}} <- prepared, do: request),
           {:ok, rows} <-
             NifCallback.call(
               NIF.observables_predict_batch_with_media(
                 source,
                 nif_requests,
                 settings,
                 troposphere,
                 ionosphere,
                 parallel?
               )
             ) do
        {:ok, stitch_media_batch(prepared, rows, detailed?)}
      end

    format_media_error(result, detailed?)
  rescue
    e in ErlangError ->
      format_media_error(NifCall.error(e, __STACKTRACE__, :observables_predict_batch_with_media), detailed?)
  end

  defp normalize_epoch_naive(%NaiveDateTime{} = dt), do: {:ok, dt}

  defp normalize_epoch_naive(%DateTime{} = dt) do
    {:ok, dt |> UtcDateTime.to_utc() |> DateTime.to_naive()}
  rescue
    _ -> {:error, :bad_epoch}
  end

  defp normalize_epoch_naive(_other), do: {:error, :bad_epoch}

  defp validate_receiver_finite({x, y, z}) do
    Numbers.finite_vec3({x, y, z}, on_error: fn _ -> :invalid_receiver end)
  end

  defp validate_receiver_finite(%{x_m: x, y_m: y, z_m: z}) do
    Numbers.finite_vec3({x, y, z}, on_error: fn _ -> :invalid_receiver end)
  end

  defp validate_receiver_finite(_other), do: {:error, :invalid_receiver}

  defp validate_batch_options(opts, detailed?) do
    with {:ok, opts} <-
           Options.validate(opts, allowed: [:parallel | @predict_keys], on_error: &format_opt_error/1),
         {:ok, settings} <- prediction_settings(opts, detailed?),
         {:ok, %{parallel: parallel?}} <- flags(opts, %{parallel: CoreDefaults.get(:batch, :parallel)}),
         do: {:ok, settings, parallel?}
  end

  defp validate_media_options(opts, batch?, detailed?) do
    media = [:ionosphere, :troposphere | @predict_keys]
    {allowed, unsupported} = if batch?, do: {[:parallel | media], []}, else: {media, [:parallel]}

    with {:ok, opts} <-
           Options.validate(opts, allowed: allowed, unsupported: unsupported, on_error: &format_opt_error/1),
         {:ok, settings} <- prediction_settings(opts, detailed?),
         {:ok, %{parallel: parallel?}} <- flags(opts, %{parallel: CoreDefaults.get(:batch, :parallel)}),
         {:ok, troposphere, ionosphere} <- media_terms(opts),
         do: {:ok, settings, troposphere, ionosphere, parallel?}
  end

  defp media_terms(opts) do
    with {:ok, troposphere} <- validate_media_troposphere(Keyword.get(opts, :troposphere, false)),
         {:ok, ionosphere} <- ionosphere_term(opts),
         do: {:ok, troposphere, ionosphere}
  end

  # The delay in the ionosphere depends on the carrier, which the caller states.
  defp ionosphere_term(opts) do
    case validate_media_ionosphere(Keyword.get(opts, :ionosphere, false)) do
      {:ok, term} when term != nil ->
        if Keyword.get(opts, :carrier_hz) == nil, do: {:error, {:missing_field, :carrier_hz}}, else: {:ok, term}

      result ->
        result
    end
  end

  defp validate_media_troposphere(false), do: {:ok, nil}
  defp validate_media_troposphere(nil), do: {:ok, nil}

  defp validate_media_troposphere(true) do
    {:ok,
     {SidereonConstants.surface_met_pressure_hpa(), SidereonConstants.surface_met_temperature_k(),
      SidereonConstants.surface_met_relative_humidity(), :niell}}
  end

  defp validate_media_troposphere(tropo_opts) do
    with {:ok, validated} <-
           Options.validate(tropo_opts,
             allowed: [:pressure_hpa, :temperature_k, :relative_humidity, :mapping],
             allow_map: true,
             on_error: fn _ -> {:invalid_option, :troposphere} end
           ) do
      map = if is_map(validated), do: validated, else: Map.new(validated)

      with {:ok, p} <-
             Numbers.finite_float(
               Map.get(map, :pressure_hpa, SidereonConstants.surface_met_pressure_hpa()),
               on_error: fn _ -> {:invalid_option, :troposphere} end
             ),
           {:ok, t} <-
             Numbers.finite_float(
               Map.get(map, :temperature_k, SidereonConstants.surface_met_temperature_k()),
               on_error: fn _ -> {:invalid_option, :troposphere} end
             ),
           {:ok, rh} <-
             Numbers.finite_float(
               Map.get(map, :relative_humidity, SidereonConstants.surface_met_relative_humidity()),
               on_error: fn _ -> {:invalid_option, :troposphere} end
             ),
           {:ok, _stated?} <- CoreDefaults.stated_weather(map),
           {:ok, mapping} <- validate_tropo_mapping(Map.get(map, :mapping, :niell)) do
        {:ok, {p, t, rh, mapping}}
      end
    end
  end

  defp validate_tropo_mapping(:niell), do: {:ok, :niell}

  defp validate_tropo_mapping({:vmf1, ah, aw}) do
    with {:ok, ah_f} <- Numbers.finite_float(ah, on_error: fn _ -> {:invalid_option, :troposphere} end),
         {:ok, aw_f} <- Numbers.finite_float(aw, on_error: fn _ -> {:invalid_option, :troposphere} end) do
      {:ok, {:vmf1, ah_f, aw_f}}
    end
  end

  defp validate_tropo_mapping(_other), do: {:error, {:invalid_option, :troposphere}}

  defp validate_media_ionosphere(nil), do: {:ok, nil}
  defp validate_media_ionosphere(false), do: {:ok, nil}

  defp validate_media_ionosphere({:klobuchar, %{alpha: alpha, beta: beta}}),
    do: validate_media_ionosphere({:klobuchar, alpha, beta})

  defp validate_media_ionosphere({:klobuchar, alpha, beta}) do
    with {:ok, a} <- Numbers.finite_tuple4(alpha, on_error: fn _ -> {:invalid_option, :ionosphere} end),
         {:ok, b} <- Numbers.finite_tuple4(beta, on_error: fn _ -> {:invalid_option, :ionosphere} end) do
      {:ok, {:klobuchar, a, b}}
    end
  end

  defp validate_media_ionosphere({:galileo_nequick_g, %{ai0: ai0, ai1: ai1, ai2: ai2}}),
    do: validate_media_ionosphere({:galileo_nequick_g, ai0, ai1, ai2})

  defp validate_media_ionosphere({:galileo_nequick_g, ai0, ai1, ai2}) do
    with {:ok, a0} <- Numbers.finite_float(ai0, on_error: fn _ -> {:invalid_option, :ionosphere} end),
         {:ok, a1} <- Numbers.finite_float(ai1, on_error: fn _ -> {:invalid_option, :ionosphere} end),
         {:ok, a2} <- Numbers.finite_float(ai2, on_error: fn _ -> {:invalid_option, :ionosphere} end) do
      {:ok, {:galileo_nequick_g, a0, a1, a2}}
    end
  end

  defp validate_media_ionosphere({:ionex, handle}) when is_reference(handle), do: {:ok, {:ionex, handle}}

  defp validate_media_ionosphere({:ionex_with_policy, handle, policy}) when is_reference(handle) do
    with {:ok, policy_term} <- SlantPolicy.to_nif_map(policy) do
      {:ok, {:ionex_with_policy, handle, policy_term}}
    end
  end

  defp validate_media_ionosphere(_other), do: {:error, {:invalid_option, :ionosphere}}

  defp format_opt_error(:not_keyword), do: {:invalid_option, :opts}
  defp format_opt_error({:wrong_struct, mod}), do: {:invalid_option, {:wrong_struct, mod}}
  defp format_opt_error({:unsupported, key}), do: {:invalid_option, {:unsupported, key}}
  defp format_opt_error({:unknown, key}), do: {:invalid_option, key}
  defp format_opt_error({:conflict, a, b}), do: {:invalid_option, {:conflict, a, b}}
  defp format_opt_error({:contradicts_data, key, reason}), do: {:invalid_option, {key, reason}}

  defp to_media_observables_map({pred_raw, range_m, media}, epoch) do
    %{prediction: to_observables_map(pred_raw, epoch), range_m: range_m, media: to_media_map(media)}
  end

  defp to_media_map({troposphere_m, ionosphere_m, total_m}),
    do: %{troposphere_m: troposphere_m, ionosphere_m: ionosphere_m, total_m: total_m}

  defp stitch_media_batch([], _results, _detailed?), do: []

  defp stitch_media_batch([{:error, reason} | rest], results, detailed?) do
    row = if detailed?, do: {:error, detailed_input_error(reason)}, else: {:error, reason}
    [row | stitch_media_batch(rest, results, detailed?)]
  end

  defp stitch_media_batch([{:ok, {_tuple, epoch}} | rest], [result | results], detailed?) do
    decoded =
      case result do
        {:ok, raw_media} -> {:ok, to_media_observables_map(raw_media, epoch)}
        {:error, %{family: _family, kind: _kind} = detail} -> {:error, detail}
        {:error, reason} when detailed? -> {:error, detailed_input_error(reason)}
        {:error, reason} -> {:error, reason}
      end

    [decoded | stitch_media_batch(rest, results, detailed?)]
  end

  defp stitch_media_batch([{:ok, {_tuple, _epoch}} | rest], [], detailed?) do
    row =
      if detailed?,
        do: {:error, detailed_input_error(:missing_prediction_result)},
        else: {:error, :missing_prediction_result}

    [row | stitch_media_batch(rest, [], detailed?)]
  end

  defp format_media_error(result, true), do: detailed_error(result)
  defp format_media_error(result, false), do: result
end

defmodule Sidereon.GNSS.Troposphere do
  @moduledoc """
  Neutral-atmosphere (tropospheric) signal-delay corrections.

  Computes the GNSS tropospheric delay over the `sidereon-core` crate as a
  Saastamoinen (1972) zenith hydrostatic and wet delay, driven by supplied
  surface meteorology, mapped to the line of sight by the Niell (1996) mapping
  functions (NMF). The zenith delays and the mapping factors are exposed
  separately, and a convenience entry composes the full slant delay.

  This is the neutral-atmosphere signal-path delay. It is **not**
  `Sidereon.Atmosphere`, which is NRLMSISE-00 neutral-atmosphere mass density for
  drag; a different quantity.

  ## Sign convention

  The tropospheric delay is **non-dispersive**: it has the same sign and
  magnitude for code and carrier phase. The returned delays are **positive
  meters** that increase the measured pseudorange; `delay_m > 0` means the
  signal arrived later and the pseudorange is too long by `delay_m`.

  ## Units at the boundary

  Elevation and latitude are degrees (`_deg`); height is the WGS84 ellipsoidal
  height in meters (`_m`). Surface meteorology is supplied as
  `%{pressure_hpa: p, temperature_k: t, relative_humidity: rh}` where pressure is
  hectopascals, temperature is kelvin, and relative humidity is a unit fraction
  in `[0, 1]` (not a percentage). A below-sea-level (negative) height is used
  with its sign.
  """

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.{NativeResult, Numbers, OptionKeys, Options, Terms}

  @typedoc "Failure reason returned by checked troposphere mapping."
  @type mapping_error :: :below_mapping_elevation | :above_mapping_elevation | :outside_mapping_height | term()

  @typedoc """
  Complete typed refusal returned by the detailed troposphere calls.

  `family` is `CoreError`, `FrameValueError`, or `TimeModelError`. `kind` is
  `INVALID_INPUT`, `FRAME_VALUE_INVALID_INPUT`, or
  `TIME_MODEL_INVALID_INPUT`; frame and time-model details also retain their
  exact `field` and `reason` strings. The NIF map always includes `field`,
  `reason`, and `debug`; fields not used by a family are `nil`.
  """
  @type core_error_detail :: %{
          required(:family) => String.t(),
          required(:kind) => String.t(),
          required(:message) => String.t(),
          required(:field) => String.t() | nil,
          required(:reason) => String.t() | nil,
          required(:debug) => String.t() | nil
        }

  @typedoc "Input failure returned by a detailed troposphere call."
  @type detailed_error ::
          {:invalid_input, core_error_detail()}
          | :bad_meteorology
          | :bad_epoch
          | {:invalid_epoch_field, atom(), term()}
          | {:value_out_of_range, atom(), term()}
          | {:invalid_argument, atom()}
          | {:arithmetic_error, atom()}
          | :nif_panicked

  @typedoc "Detailed troposphere result with typed input and core refusals."
  @type detailed_result(value) :: {:ok, value} | {:error, detailed_error()}

  @doc """
  Zenith hydrostatic and wet tropospheric delays from supplied meteorology.

  ## Options

    * `:model` - `:saastamoinen` (default), `:zwd_altitude_scaled` (default
      exponential ZWD profile), or `{:zwd_altitude_scaled, profile}` where
      `profile` is a keyword list or map with optional `:min_m` (default `-500.0`),
      `:max_m` (default `9000.0`), `:altitude_clamp` (`{min_m, max_m}` or
      `%{min_m: ..., max_m: ...}`), `:sea_level_zenith_wet_delay_m` (default `0.25`),
      and `:wet_scale_height_m` (default `2000.0`).

  Returns `{:ok, %{dry_m: dry, wet_m: wet}}` (both positive meters) or
  `{:error, reason}`. The hydrostatic delay carries the gravity correction for
  the receiver latitude and height.
  """
  @spec zenith_delay(number(), number(), map(), keyword()) ::
          {:ok, %{dry_m: float(), wet_m: float()}} | {:error, term()}
  def zenith_delay(lat_deg, height_m, met, opts \\ []) do
    with {:ok, p, t, rh} <- meteorology(met),
         {:ok, model} <- validate_zenith_options(opts) do
      case NIF.tropo_zenith_delay_with_model(model, lat_deg / 1.0, height_m / 1.0, p, t, rh) do
        {dry_m, wet_m} when is_number(dry_m) and is_number(wet_m) ->
          {:ok, %{dry_m: dry_m, wet_m: wet_m}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tropo_zenith_delay)
  end

  @doc """
  Detailed sibling of `zenith_delay/3,4` that returns complete typed refusals.

  Successful values match `zenith_delay/3,4`. Core errors retain their kind,
  message, and debug detail; frame-value and time-model errors retain their
  family, message, exact field, and reason. The original `zenith_delay/3,4`
  continues to return its established error atom.
  """
  @spec zenith_delay_detailed(number(), number(), map(), keyword()) ::
          detailed_result(%{dry_m: float(), wet_m: float()})
  def zenith_delay_detailed(lat_deg, height_m, met, opts \\ []) do
    with {:ok, p, t, rh} <- meteorology(met),
         {:ok, model} <- validate_zenith_options(opts) do
      case NIF.tropo_zenith_delay_with_model_detailed(model, lat_deg / 1.0, height_m / 1.0, p, t, rh) do
        {dry_m, wet_m} when is_number(dry_m) and is_number(wet_m) ->
          {:ok, %{dry_m: dry_m, wet_m: wet_m}}

        {:error, {kind, detail}} ->
          {:error, {kind, detail}}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tropo_zenith_delay_detailed)
  end

  @doc """
  Tropospheric hydrostatic and wet mapping factors at an elevation.

  `epoch` is a `NaiveDateTime` or `{{y, m, d}, {h, min, s}}` tuple interpreted
  in GPST (the Niell seasonal term uses the day-of-year and VMF1 uses the
  modified Julian date).

  ## Options

    * `:model` - `:niell` (default) or `{:vmf1, ah, aw}` where `ah` and `aw`
      are finite VMF1 hydrostatic and wet `a` coefficients. Each VMF1 factor is
      the exact value of the published equations (Boehm, Werl and Schuh 2006, IERS
      Conventions 2010), rounded once to the nearest double.

  Returns `{:ok, %{dry: dry, wet: wet}}` (dimensionless) or `{:error, reason}`.
  Mapping rejects elevations below its 3 degree validity bound with
  `{:error, :below_mapping_elevation}`.
  """
  @spec mapping(number(), number(), number(), NaiveDateTime.t() | tuple(), keyword()) ::
          {:ok, %{dry: float(), wet: float()}} | {:error, mapping_error()}
  def mapping(elevation_deg, lat_deg, height_m, epoch, opts \\ []) do
    with {:ok, {jd_whole, jd_fraction}} <- Sidereon.GNSS.Time.epoch_to_split_jd(epoch),
         {:ok, model} <- validate_mapping_options(opts) do
      case NIF.tropo_mapping_factors_with_model(
             model,
             elevation_deg / 1.0,
             lat_deg / 1.0,
             height_m / 1.0,
             jd_whole,
             jd_fraction
           ) do
        {dry, wet} when is_number(dry) and is_number(wet) -> {:ok, %{dry: dry, wet: wet}}
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tropo_mapping_factors)
  end

  @doc """
  Detailed sibling of `mapping/4,5` that returns complete typed refusals,
  including field and reason for frame-value and time-model constructor errors.

  The legacy mapping function keeps returning its existing error categories.
  """
  @spec mapping_detailed(number(), number(), number(), NaiveDateTime.t() | tuple(), keyword()) ::
          detailed_result(%{dry: float(), wet: float()})
  def mapping_detailed(elevation_deg, lat_deg, height_m, epoch, opts \\ []) do
    with {:ok, {jd_whole, jd_fraction}} <- Sidereon.GNSS.Time.epoch_to_split_jd(epoch),
         {:ok, model} <- validate_mapping_options(opts) do
      case NIF.tropo_mapping_factors_with_model_detailed(
             model,
             elevation_deg / 1.0,
             lat_deg / 1.0,
             height_m / 1.0,
             jd_whole,
             jd_fraction
           ) do
        {dry, wet} when is_number(dry) and is_number(wet) -> {:ok, %{dry: dry, wet: wet}}
        {:error, {kind, detail}} -> {:error, {kind, detail}}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tropo_mapping_factors_detailed)
  end

  @doc """
  Full slant tropospheric delay in positive meters.

  Composes the Saastamoinen zenith delays with the Niell mapping at the given
  elevation. `epoch` sets the seasonal day-of-year (interpreted in GPST without
  leap-second shifting, matching `Sidereon.GNSS.Time`). All inputs are validated
  by the engine before evaluation, returning `{:ok, 0.0}` for valid sub-horizon
  elevations or out-of-range heights and `{:error, reason}` for invalid inputs.
  """
  @spec slant_delay(number(), number(), number(), number(), map(), NaiveDateTime.t() | tuple()) ::
          {:ok, float()} | {:error, term()}
  def slant_delay(elevation_deg, lat_deg, lon_deg, height_m, met, epoch) do
    with {:ok, p, t, rh} <- meteorology(met),
         {:ok, {jd_whole, jd_fraction}} <- Sidereon.GNSS.Time.epoch_to_split_jd(epoch) do
      case NIF.tropo_slant_delay(
             elevation_deg / 1.0,
             lat_deg / 1.0,
             lon_deg / 1.0,
             height_m / 1.0,
             p,
             t,
             rh,
             jd_whole,
             jd_fraction
           ) do
        delay when is_number(delay) -> {:ok, delay}
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tropo_slant_delay)
  end

  @doc """
  Detailed sibling of `slant_delay/6` that returns complete typed refusals,
  including field and reason for frame-value and time-model constructor errors.

  All inputs are validated before evaluation, matching the core `tropo_slant`
  contract.
  """
  @spec slant_delay_detailed(number(), number(), number(), number(), map(), NaiveDateTime.t() | tuple()) ::
          detailed_result(float())
  def slant_delay_detailed(elevation_deg, lat_deg, lon_deg, height_m, met, epoch) do
    with {:ok, p, t, rh} <- meteorology(met),
         {:ok, {jd_whole, jd_fraction}} <- Sidereon.GNSS.Time.epoch_to_split_jd(epoch) do
      case NIF.tropo_slant_delay_detailed(
             elevation_deg / 1.0,
             lat_deg / 1.0,
             lon_deg / 1.0,
             height_m / 1.0,
             p,
             t,
             rh,
             jd_whole,
             jd_fraction
           ) do
        delay when is_number(delay) -> {:ok, delay}
        {:error, {kind, detail}} -> {:error, {kind, detail}}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tropo_slant_delay_detailed)
  end

  @doc """
  Evaluate the exponential altitude-scaled zenith wet delay (`ZwdProfile`) at
  `height_m`.

  Options match the `ZwdProfile` fields: `:min_m` (default `-500.0`), `:max_m`
  (default `9000.0`), `:altitude_clamp` (`{min_m, max_m}` or
  `%{min_m: ..., max_m: ...}`), `:sea_level_zenith_wet_delay_m` (default `0.25`),
  and `:wet_scale_height_m` (default `2000.0`).
  """
  @spec zwd_zenith_wet_delay(number(), keyword()) :: {:ok, float()} | {:error, term()}
  def zwd_zenith_wet_delay(height_m, opts \\ []) do
    with {:ok, h} <- Numbers.finite_float(height_m, on_error: &{:invalid_field, :height_m, &1}),
         {:ok, {min_m, max_m, zwd0, scale_h}} <- validate_zwd_profile(opts, false) do
      NIF.tropo_zwd_zenith_wet_delay(h, min_m, max_m, zwd0, scale_h)
      |> NativeResult.wrap_value()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tropo_zwd_zenith_wet_delay)
  end

  @doc "Detailed sibling of `zwd_zenith_wet_delay/2` returning typed core refusals."
  @spec zwd_zenith_wet_delay_detailed(number(), keyword()) :: detailed_result(float())
  def zwd_zenith_wet_delay_detailed(height_m, opts \\ []) do
    with {:ok, h} <- Numbers.finite_float(height_m, on_error: &{:invalid_field, :height_m, &1}),
         {:ok, {min_m, max_m, zwd0, scale_h}} <- validate_zwd_profile(opts, false) do
      NIF.tropo_zwd_zenith_wet_delay_detailed(h, min_m, max_m, zwd0, scale_h)
      |> NativeResult.wrap_value()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tropo_zwd_zenith_wet_delay_detailed)
  end

  @doc """
  Compute the altitude-scaled exponential ZWD slant delay (`tropo_zwd_delay_xyz`)
  from satellite and receiver ECEF positions (metres) and a day-of-year (`1..366`,
  or `%{day_of_year: doy, unix_nanos: ns}`).

  ## Options

    * `:profile` - optional `ZwdProfile` keyword list or map (defaults to
      `min_m: -500.0`, `max_m: 9000.0`, `sea_level_zenith_wet_delay_m: 0.25`,
      `wet_scale_height_m: 2000.0`); profile keys may also be passed directly.
    * `:receiver_lla` - optional `{lon_deg, lat_deg, height_m}` or
      `%{lon_deg: ..., lat_deg: ..., height_m: ...}` override; when omitted,
      computed from `receiver_ecef_m` via WGS84 `itrs_to_geodetic`.
  """
  @spec zwd_slant_delay_xyz(
          {number(), number(), number()},
          {number(), number(), number()},
          integer() | map(),
          keyword()
        ) :: {:ok, float()} | {:error, term()}
  def zwd_slant_delay_xyz(sat_ecef_m, receiver_ecef_m, day_of_year_or_epoch, opts \\ []) do
    do_zwd_slant_delay_xyz(sat_ecef_m, receiver_ecef_m, day_of_year_or_epoch, opts, false)
  end

  @doc "Detailed sibling of `zwd_slant_delay_xyz/4` returning typed core refusals."
  @spec zwd_slant_delay_xyz_detailed(
          {number(), number(), number()},
          {number(), number(), number()},
          integer() | map(),
          keyword()
        ) :: detailed_result(float())
  def zwd_slant_delay_xyz_detailed(sat_ecef_m, receiver_ecef_m, day_of_year_or_epoch, opts \\ []) do
    do_zwd_slant_delay_xyz(sat_ecef_m, receiver_ecef_m, day_of_year_or_epoch, opts, true)
  end

  @doc """
  Tropospheric hydrostatic and wet mapping factors at an
  `Sidereon.GNSS.Time.RtklibEpoch`.

  Preserves the full binary64 fractional second of `epoch` when evaluating the
  day-of-year (Niell) or modified Julian date (VMF1).

  ## Options

    * `:model` - `:niell` (default) or `{:vmf1, ah, aw}` where `ah` and `aw`
      are finite hydrostatic and wet VMF1 `a` coefficients.

  Returns `{:ok, %{dry: dry, wet: wet}}` or `{:error, reason}`.
  """
  @spec mapping_at_rtklib_epoch(number(), number(), number(), RtklibEpoch.t(), keyword()) ::
          {:ok, %{dry: float(), wet: float()}} | {:error, term()}
  def mapping_at_rtklib_epoch(elevation_deg, lat_deg, height_m, epoch, opts \\ []) do
    with {:ok, el} <- Numbers.finite_float(elevation_deg, on_error: &{:invalid_field, :elevation_deg, &1}),
         {:ok, lat} <- Numbers.finite_float(lat_deg, on_error: &{:invalid_field, :lat_deg, &1}),
         {:ok, h} <- Numbers.finite_float(height_m, on_error: &{:invalid_field, :height_m, &1}),
         {:ok, handle} <- rtklib_epoch_handle(epoch),
         {:ok, model} <- validate_mapping_options(opts) do
      NIF.tropo_mapping_at_rtklib_epoch(model, el, lat, h, handle)
      |> NativeResult.map_value(fn {dry, wet} -> %{dry: dry, wet: wet} end)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tropo_mapping_at_rtklib_epoch)
  end

  @doc """
  Detailed sibling of `mapping_at_rtklib_epoch/5` returning typed core refusals.
  """
  @spec mapping_at_rtklib_epoch_detailed(number(), number(), number(), RtklibEpoch.t(), keyword()) ::
          detailed_result(%{dry: float(), wet: float()})
  def mapping_at_rtklib_epoch_detailed(elevation_deg, lat_deg, height_m, epoch, opts \\ []) do
    with {:ok, el} <- Numbers.finite_float(elevation_deg, on_error: &{:invalid_field, :elevation_deg, &1}),
         {:ok, lat} <- Numbers.finite_float(lat_deg, on_error: &{:invalid_field, :lat_deg, &1}),
         {:ok, h} <- Numbers.finite_float(height_m, on_error: &{:invalid_field, :height_m, &1}),
         {:ok, handle} <- rtklib_epoch_handle(epoch),
         {:ok, model} <- validate_mapping_options(opts) do
      NIF.tropo_mapping_at_rtklib_epoch_detailed(model, el, lat, h, handle)
      |> NativeResult.map_value(fn {dry, wet} -> %{dry: dry, wet: wet} end)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tropo_mapping_at_rtklib_epoch_detailed)
  end

  @doc """
  Full slant tropospheric delay in positive meters at an
  `Sidereon.GNSS.Time.RtklibEpoch`.

  Matches `slant_delay/6` while reading the whole seconds and binary64 second
  fraction of `epoch` directly without projecting onto integer nanoseconds or a
  split-Julian-date day fraction. All inputs are validated before evaluation,
  returning `{:ok, 0.0}` for valid sub-horizon elevations or out-of-range
  heights and `{:error, reason}` for invalid inputs.
  """
  @spec slant_delay_at_rtklib_epoch(number(), number(), number(), number(), map(), RtklibEpoch.t()) ::
          {:ok, float()} | {:error, term()}
  def slant_delay_at_rtklib_epoch(elevation_deg, lat_deg, lon_deg, height_m, met, epoch) do
    with {:ok, el} <- Numbers.finite_float(elevation_deg, on_error: &{:invalid_field, :elevation_deg, &1}),
         {:ok, lat} <- Numbers.finite_float(lat_deg, on_error: &{:invalid_field, :lat_deg, &1}),
         {:ok, lon} <- Numbers.finite_float(lon_deg, on_error: &{:invalid_field, :lon_deg, &1}),
         {:ok, h} <- Numbers.finite_float(height_m, on_error: &{:invalid_field, :height_m, &1}),
         {:ok, p, t, rh} <- meteorology_checked(met),
         {:ok, handle} <- rtklib_epoch_handle(epoch) do
      NIF.tropo_slant_at_rtklib_epoch(el, lat, lon, h, p, t, rh, handle)
      |> NativeResult.wrap_value()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tropo_slant_at_rtklib_epoch)
  end

  @doc """
  Detailed sibling of `slant_delay_at_rtklib_epoch/6` returning typed core refusals.
  """
  @spec slant_delay_at_rtklib_epoch_detailed(number(), number(), number(), number(), map(), RtklibEpoch.t()) ::
          detailed_result(float())
  def slant_delay_at_rtklib_epoch_detailed(elevation_deg, lat_deg, lon_deg, height_m, met, epoch) do
    with {:ok, el} <- Numbers.finite_float(elevation_deg, on_error: &{:invalid_field, :elevation_deg, &1}),
         {:ok, lat} <- Numbers.finite_float(lat_deg, on_error: &{:invalid_field, :lat_deg, &1}),
         {:ok, lon} <- Numbers.finite_float(lon_deg, on_error: &{:invalid_field, :lon_deg, &1}),
         {:ok, h} <- Numbers.finite_float(height_m, on_error: &{:invalid_field, :height_m, &1}),
         {:ok, p, t, rh} <- meteorology_checked(met),
         {:ok, handle} <- rtklib_epoch_handle(epoch) do
      NIF.tropo_slant_at_rtklib_epoch_detailed(el, lat, lon, h, p, t, rh, handle)
      |> NativeResult.wrap_value()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tropo_slant_at_rtklib_epoch_detailed)
  end

  # --- helpers -------------------------------------------------------------

  defp meteorology(%{pressure_hpa: p, temperature_k: t, relative_humidity: rh})
       when is_number(p) and is_number(t) and is_number(rh) do
    {:ok, p / 1.0, t / 1.0, rh / 1.0}
  end

  defp meteorology(_other), do: {:error, :bad_meteorology}

  defp meteorology_checked(%{pressure_hpa: p, temperature_k: t, relative_humidity: rh}) do
    with {:ok, pf} <- Numbers.finite_float(p, on_error: fn _ -> :bad_meteorology end),
         {:ok, tf} <- Numbers.finite_float(t, on_error: fn _ -> :bad_meteorology end),
         {:ok, rhf} <- Numbers.finite_float(rh, on_error: fn _ -> :bad_meteorology end) do
      {:ok, pf, tf, rhf}
    end
  end

  defp meteorology_checked(_other), do: {:error, :bad_meteorology}

  defp rtklib_epoch_handle(epoch) do
    with {:ok, %RtklibEpoch{handle: handle}} <- Terms.struct_of(epoch, RtklibEpoch, fn _ -> :bad_epoch end) do
      if is_reference(handle), do: {:ok, handle}, else: {:error, :bad_epoch}
    end
  end

  defp validate_mapping_options(opts) do
    with {:ok, opts} <-
           Options.validate(opts,
             allowed: [:model],
             on_error: &format_option_error/1
           ) do
      case Keyword.get(opts, :model, :niell) do
        :niell ->
          {:ok, :niell}

        {:vmf1, ah, aw} ->
          with {:ok, ah_f} <-
                 Numbers.finite_float(ah, on_error: fn _ -> {:invalid_option, {:model, {:vmf1, ah, aw}}} end),
               {:ok, aw_f} <-
                 Numbers.finite_float(aw, on_error: fn _ -> {:invalid_option, {:model, {:vmf1, ah, aw}}} end) do
            {:ok, {:vmf1, ah_f, aw_f}}
          end

        other ->
          {:error, {:invalid_option, {:model, other}}}
      end
    end
  end

  defp do_zwd_slant_delay_xyz(sat_ecef_m, receiver_ecef_m, day_of_year_or_epoch, opts, detailed?) do
    nif = if detailed?, do: :tropo_zwd_delay_xyz_detailed, else: :tropo_zwd_delay_xyz

    with {:ok, sat} <- Numbers.finite_vec3(sat_ecef_m, on_error: &{:invalid_field, :sat_ecef_m, &1}),
         {:ok, rx} <- Numbers.finite_vec3(receiver_ecef_m, on_error: &{:invalid_field, :receiver_ecef_m, &1}),
         {:ok, unix_nanos, doy} <- parse_zwd_epoch(day_of_year_or_epoch),
         {:ok, {min_m, max_m, zwd0, scale_h}, receiver_lla} <- validate_zwd_xyz_options(opts) do
      apply(NIF, nif, [sat, rx, unix_nanos, doy, min_m, max_m, zwd0, scale_h, receiver_lla])
      |> NativeResult.wrap_value()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :tropo_zwd_delay_xyz)
  end

  defp parse_zwd_epoch(doy) when is_integer(doy) and doy >= 0 and doy <= 65_535, do: {:ok, 0, doy}

  defp parse_zwd_epoch(%{day_of_year: doy} = epoch) when is_integer(doy) and doy >= 0 and doy <= 65_535 do
    unix_nanos = Map.get(epoch, :unix_nanos, 0)

    if is_integer(unix_nanos) and unix_nanos >= -9_223_372_036_854_775_808 and
         unix_nanos <= 9_223_372_036_854_775_807 do
      {:ok, unix_nanos, doy}
    else
      {:error, :bad_epoch}
    end
  end

  defp parse_zwd_epoch(_other), do: {:error, :bad_epoch}

  defp validate_zenith_options(opts) do
    with {:ok, opts} <-
           Options.validate(opts,
             allowed: [:model],
             on_error: &format_option_error/1
           ) do
      case Keyword.get(opts, :model, :saastamoinen) do
        :saastamoinen ->
          {:ok, :saastamoinen}

        :zwd_altitude_scaled ->
          {:ok, :zwd_altitude_scaled}

        {:zwd_altitude_scaled, profile} ->
          with {:ok, {min_m, max_m, zwd0, scale_h}} <- validate_zwd_profile(profile, true) do
            {:ok, {:zwd_altitude_scaled, min_m, max_m, zwd0, scale_h}}
          end

        other ->
          {:error, {:invalid_option, {:model, other}}}
      end
    end
  end

  defp validate_zwd_profile(opts, allow_map) do
    with {:ok, validated} <-
           Options.validate(opts,
             allowed: [:min_m, :max_m, :altitude_clamp, :sea_level_zenith_wet_delay_m, :wet_scale_height_m],
             allow_map: allow_map,
             on_error: &format_option_error/1
           ) do
      map = if is_map(validated), do: validated, else: Map.new(validated)

      with {:ok, min_m, max_m} <- parse_altitude_clamp(map),
           {:ok, zwd0} <-
             Numbers.finite_float(
               Map.get(map, :sea_level_zenith_wet_delay_m, CoreDefaults.get(:zwd, :sea_level_m)),
               on_error: &{:invalid_option, {:sea_level_zenith_wet_delay_m, &1}}
             ),
           {:ok, scale_h} <-
             Numbers.finite_float(
               Map.get(map, :wet_scale_height_m, CoreDefaults.get(:zwd, :scale_height_m)),
               on_error: &{:invalid_option, {:wet_scale_height_m, &1}}
             ) do
        {:ok, {min_m, max_m, zwd0, scale_h}}
      end
    end
  end

  defp parse_altitude_clamp(%{altitude_clamp: clamp} = map) do
    if Map.has_key?(map, :min_m) or Map.has_key?(map, :max_m) do
      {:error, {:invalid_option, {:conflict, :altitude_clamp, :min_m}}}
    else
      case clamp do
        {lo, hi} ->
          Numbers.finite_pair({lo, hi}, on_error: fn _ -> {:invalid_option, {:altitude_clamp, clamp}} end)
          |> case do
            {:ok, {lo_f, hi_f}} -> {:ok, lo_f, hi_f}
            {:error, _} = err -> err
          end

        %{min_m: lo, max_m: hi} ->
          Numbers.finite_pair({lo, hi}, on_error: fn _ -> {:invalid_option, {:altitude_clamp, clamp}} end)
          |> case do
            {:ok, {lo_f, hi_f}} -> {:ok, lo_f, hi_f}
            {:error, _} = err -> err
          end

        _other ->
          {:error, {:invalid_option, {:altitude_clamp, clamp}}}
      end
    end
  end

  defp parse_altitude_clamp(map) do
    with {:ok, lo} <-
           Numbers.finite_float(Map.get(map, :min_m, CoreDefaults.get(:zwd, :min_m)),
             on_error: &{:invalid_option, {:min_m, &1}}
           ),
         {:ok, hi} <-
           Numbers.finite_float(Map.get(map, :max_m, CoreDefaults.get(:zwd, :max_m)),
             on_error: &{:invalid_option, {:max_m, &1}}
           ) do
      {:ok, lo, hi}
    end
  end

  defp validate_zwd_xyz_options(opts) do
    with {:ok, opts} <-
           Options.validate(opts,
             allowed: [
               :profile,
               :receiver_lla,
               :min_m,
               :max_m,
               :altitude_clamp,
               :sea_level_zenith_wet_delay_m,
               :wet_scale_height_m
             ],
             on_error: &format_option_error/1
           ),
         opts = OptionKeys.stated(opts),
         {:ok, receiver_lla} <- parse_receiver_lla(Keyword.get(opts, :receiver_lla)),
         {:ok, profile_tuple} <-
           (case Keyword.fetch(opts, :profile) do
              {:ok, profile} ->
                if Enum.any?(
                     [:min_m, :max_m, :altitude_clamp, :sea_level_zenith_wet_delay_m, :wet_scale_height_m],
                     &Keyword.has_key?(opts, &1)
                   ) do
                  {:error, {:invalid_option, {:conflict, :profile, :min_m}}}
                else
                  validate_zwd_profile(profile, true)
                end

              :error ->
                opts
                |> Keyword.delete(:receiver_lla)
                |> validate_zwd_profile(false)
            end) do
      {:ok, profile_tuple, receiver_lla}
    end
  end

  defp parse_receiver_lla(nil), do: {:ok, nil}

  defp parse_receiver_lla({lon, lat, h}) do
    Numbers.finite_vec3({lon, lat, h}, on_error: fn _ -> {:invalid_option, {:receiver_lla, {lon, lat, h}}} end)
  end

  defp parse_receiver_lla(%{lon_deg: lon, lat_deg: lat, height_m: h} = lla) do
    Numbers.finite_vec3({lon, lat, h}, on_error: fn _ -> {:invalid_option, {:receiver_lla, lla}} end)
  end

  defp parse_receiver_lla(other), do: {:error, {:invalid_option, {:receiver_lla, other}}}

  defp format_option_error(:not_keyword), do: {:invalid_option, :opts}
  defp format_option_error({:wrong_struct, mod}), do: {:invalid_option, {:wrong_struct, mod}}
  defp format_option_error({:unsupported, key}), do: {:invalid_option, {:unsupported, key}}
  defp format_option_error({:unknown, key}), do: {:invalid_option, key}
  defp format_option_error({:conflict, a, b}), do: {:invalid_option, {:conflict, a, b}}
  defp format_option_error({:contradicts_data, key, reason}), do: {:invalid_option, {key, reason}}
end

defmodule Sidereon.GNSS.SBAS do
  @moduledoc """
  Satellite-based augmentation corrections.

  The correction store, SBAS message decoding, corrected broadcast ephemeris
  source, and corrected SPP solve all delegate to the core SBAS implementation.

  By default a corrected ephemeris accepts fast corrections within 30 seconds
  of their message, including system latency, and long-term corrections within
  1800 seconds of their reference epoch. Pass `:max_staleness_s` to any store
  constructor to set a common age limit instead. With `allow_partial: true`,
  either fresh correction can be used on its own.
  """

  use Sidereon.Validation.OptionKeys

  alias __MODULE__.{ProtectionGeometry, SbasErrorModel, SbasKMultipliers, SbasPlError, SbasProtection}
  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.ARAIM
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Core.Types
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.Time
  alias Sidereon.GNSS.Time.ExactEpoch
  alias Sidereon.GNSS.Time.ExactEpochQuery
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.{NativeResult, Numbers, Options, Terms}

  @enforce_keys [:handle]
  defstruct [:handle]

  @type t :: %__MODULE__{handle: reference()}
  @type epoch :: NaiveDateTime.t() | tuple() | number()
  @type sbas_encode_error_fields :: %{
          variant: String.t(),
          message_type: non_neg_integer() | nil,
          field: String.t() | nil,
          index: non_neg_integer() | nil,
          value: String.t() | nil,
          width: non_neg_integer() | nil,
          signed: boolean() | nil,
          preamble: non_neg_integer() | nil,
          bytes: non_neg_integer() | nil,
          bits_past_payload: boolean() | nil,
          part: String.t() | nil,
          expected: [integer()] | nil,
          found: [integer()] | nil,
          expected_count: non_neg_integer() | nil,
          found_count: non_neg_integer() | nil,
          half: non_neg_integer() | nil,
          velocity_code: boolean() | nil,
          record: non_neg_integer() | nil,
          reason: String.t() | nil
        }
  @type error ::
          :not_found
          | :invalid_input
          | String.t()
          | {:sbas_encode_error, sbas_encode_error_fields()}
          | {:invalid_option, atom()}
          | Sidereon.argument_error()
  @type policy :: :strict | :lenient
  @message_kinds [
    :do_not_use,
    :prn_mask,
    :fast_corrections,
    :integrity,
    :fast_degradation,
    :geo_nav,
    :network_time,
    :geo_almanac,
    :igp_mask,
    :mixed_corrections,
    :long_term_corrections,
    :iono_delays,
    :unsupported
  ]
  @payload_fields [
    :data,
    :iodp,
    :iodf,
    :iodf_by_block,
    :mask,
    :prc,
    :udrei,
    :system_latency_s,
    :ai,
    :time_of_day_s,
    :ura,
    :x_m,
    :y_m,
    :z_m,
    :x_rate_m_s,
    :y_rate_m_s,
    :z_rate_m_s,
    :x_accel_m_s2,
    :y_accel_m_s2,
    :z_accel_m_s2,
    :a_gf0_s,
    :a_gf1_s_s,
    :band_number,
    :block_id,
    :iodi,
    :mixed_fast,
    :long_term,
    :halves,
    :entries,
    :reserved
  ]
  @mixed_fast_fields [:iodf, :iodp, :block_id, :prc, :udrei, :reserved]
  @long_half_fields [:velocity_code, :iodp, :records, :reserved]
  @long_record_fields [
    :monitored_index,
    :iode,
    :delta_x,
    :delta_y,
    :delta_z,
    :delta_x_rate,
    :delta_y_rate,
    :delta_z_rate,
    :delta_a_f0,
    :delta_a_f1,
    :time_of_day_s
  ]
  @igp_delay_fields [:vertical_delay, :givei]

  @type iono_variance_model :: :rtklib_age_scaled | :do229
  @type departure ::
          {:unrecognized_preamble, 0..255}
          | {:declared_message_type, 0..63, 0..63}

  defmodule IonoGrid do
    @moduledoc """
    Resource-backed SBAS ionospheric delay grid supporting both RTKLIB
    age-scaled (`:rtklib_age_scaled`) and RTCA DO-229D (`:do229`) slant
    variance evaluation.

    Receiver positions are supplied as `{lat_deg, lon_deg, height_m}`, with
    elevation and azimuth angles in degrees.
    """

    alias Sidereon.GNSS.SBAS
    alias Sidereon.NIF
    alias Sidereon.NifCall
    alias Sidereon.Validation.{NativeResult, Numbers, Options, Terms}

    @enforce_keys [:handle]
    defstruct [:handle]

    @type t :: %__MODULE__{handle: reference()}
    @type igp_input ::
            %{
              required(:vertical_delay_m) => number(),
              required(:t0_j2000_s) => number(),
              optional(:latitude_deg) => number(),
              optional(:longitude_deg) => number(),
              optional(:lat_deg) => number(),
              optional(:lon_deg) => number(),
              optional(:give_variance_m2) => number() | nil
            }
            | {number(), number(), number(), number() | nil, number()}

    @allowed_new_options [:variance_model]
    @unsupported_new_options [:sbas_iono_grid, :mode, :max_pdop, :max_gdop, :earth_rotation, :huber]

    @doc """
    Build an SBAS ionospheric grid from IGP records and an IODI byte (`0..255`).

    For the interpolation the records are the points of the IGP mask. A grid made from the
    points of another one does not know that grid's points that are not monitored or "do not
    use", so it can give a delay and a variance where the other gives none. Of several
    records for one point the first is taken.

    Options:
      * `:variance_model` - `:do229` (default) or `:rtklib_age_scaled`.
    """
    @spec new([igp_input()], 0..255, keyword()) :: {:ok, t()} | {:error, term()}
    def new(igps, iodi, opts \\ []) do
      with {:ok, igps} <- Terms.list(igps, fn _ -> :invalid_input end),
           {:ok, iodi} <- Numbers.integer(iodi, :u8, on_error: fn _ -> :invalid_input end),
           {:ok, opts} <- validate_new_options(opts),
           {:ok, model} <-
             validate_variance_model(Keyword.get(opts, :variance_model, CoreDefaults.get(:sbas, :variance_model))),
           {:ok, tuples} <- encode_igps(igps) do
        NIF.sbas_iono_grid_new(tuples, iodi, model)
        |> NativeResult.map_value(&%__MODULE__{handle: &1})
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_iono_grid_new)
    end

    defp validate_new_options(opts) do
      Options.validate(opts,
        allowed: @allowed_new_options,
        unsupported: @unsupported_new_options,
        on_error: fn
          {:unsupported, key} -> {:unsupported_option, key}
          {:unknown, key} -> {:invalid_option, key}
          _ -> {:invalid_option, :opts}
        end
      )
    end

    @doc """
    Extract a resource-backed ionospheric grid for `geo_id` from an SBAS
    correction store, preserving per-band entries and each IGP's `t0_j2000_s`.
    """
    @spec from_store(SBAS.t(), String.t()) :: {:ok, t()} | {:error, term()}
    def from_store(%SBAS{handle: store_handle}, geo_id) when is_binary(geo_id) do
      case NIF.sbas_iono_grid_from_store(store_handle, geo_id) do
        {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
        {:error, _} = err -> err
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_iono_grid_from_store)
    end

    def from_store(_store, _geo_id), do: {:error, :invalid_input}

    @doc """
    What the grid holds: `:iodi`, `:variance_model`, the usable points `:igps`, and the
    points `:unavailable_igps` whose latest entry makes them unusable.

    An unavailable point has `:latitude_deg`, `:longitude_deg`, the broadcast
    `:vertical_delay` and `:givei`, and the `:reason`: `:do_not_use` for a delay of 511 and
    `:not_monitored` for a GIVEI of 15.
    """
    @spec info(t()) :: map()
    def info(%__MODULE__{handle: handle}), do: NIF.sbas_iono_grid_info(handle)

    @doc """
    Return the variance model configured on this grid (`:rtklib_age_scaled` or
    `:do229`).
    """
    @spec variance_model(t()) :: SBAS.iono_variance_model()
    def variance_model(%__MODULE__{handle: handle}), do: NIF.sbas_iono_grid_variance_model(handle)

    @doc """
    The variance in m² of the vertical delay at a pierce point, from the GIVE variances of
    the grid points that ICAO Annex 10 (Volume I, Appendix B, 3.5.5.5.4) and DO-229 select
    from the IGP mask. `slant_delay_m/5` takes the same points and weights.

    `{:ok, nil}` where no points are selected, where a selected point is "do not use" or had
    no delay so far, where a selected point is not monitored and the other three cannot be
    used, and where a point that is used has no GIVE variance.
    """
    @spec variance_at_ipp(t(), number(), number()) :: {:ok, float() | nil} | {:error, term()}
    def variance_at_ipp(%__MODULE__{handle: handle}, latitude_deg, longitude_deg) do
      with {:ok, latitude} <- Numbers.finite_float(latitude_deg, on_error: &num_error/1),
           {:ok, longitude} <- Numbers.finite_float(longitude_deg, on_error: &num_error/1),
           do: {:ok, NIF.sbas_iono_grid_variance_at_ipp(handle, latitude, longitude)}
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_iono_grid_variance_at_ipp)
    end

    @doc """
    Return a copy of this grid configured with `model` (`:rtklib_age_scaled` or
    `:do229`).
    """
    @spec with_variance_model(t(), SBAS.iono_variance_model()) :: {:ok, t()} | {:error, term()}
    def with_variance_model(%__MODULE__{handle: handle}, model) do
      with {:ok, model} <- validate_variance_model(model) do
        NIF.sbas_iono_grid_with_variance_model(handle, model)
        |> NativeResult.map_value(&%__MODULE__{handle: &1})
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_iono_grid_with_variance_model)
    end

    def with_variance_model(_grid, _model), do: {:error, :invalid_input}

    @doc """
    Slant ionospheric delay in metres at `receiver_deg = {lat_deg, lon_deg, height_m}`,
    `elevation_deg`, `azimuth_deg`, scaled to `frequency_hz`.

    The grid points are those that ICAO Annex 10 (Volume I, Appendix B, 3.5.5.5.4) and
    DO-229 select from the IGP mask, and not always those of RTKLIB `sbsioncorr`. The
    variances of the grid and `Sidereon.GNSS.SBAS.SbasErrorModel.from_store/6` take the
    same points and weights.

    `{:ok, nil}` where no points are selected, where a selected point is "do not use" or had
    no delay so far, where a selected point is not monitored and the other three cannot be
    used, for a receiver at or above the ionospheric shell, for a line of sight that does
    not cross the shell ahead of the receiver, for a frequency that is not positive, or
    where the delay is beyond the range of a double.
    """
    @spec slant_delay_m(t(), {number(), number(), number()}, number(), number(), number()) ::
            {:ok, float() | nil} | {:error, term()}
    def slant_delay_m(grid, receiver_deg, elevation_deg, azimuth_deg, frequency_hz) do
      with {:ok, %__MODULE__{handle: handle}} <- Terms.struct_of(grid, __MODULE__, fn _ -> :invalid_input end),
           {:ok, receiver} <- Numbers.finite_vec3(receiver_deg, on_error: &num_error/1),
           {:ok, el} <- Numbers.finite_float(elevation_deg, on_error: &num_error/1),
           {:ok, az} <- Numbers.finite_float(azimuth_deg, on_error: &num_error/1),
           {:ok, freq} <- Numbers.finite_float(frequency_hz, on_error: &num_error/1) do
        NIF.sbas_iono_grid_slant_delay_m(handle, receiver, el, az, freq)
        |> NativeResult.wrap_value()
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_iono_grid_slant_delay_m)
    end

    @doc """
    Slant ionospheric delay variance in m² at `epoch` (J2000 seconds or civil
    epoch), using the grid's configured variance model.

    The grid points and weights are those of `slant_delay_m/5`. `{:ok, nil}` where
    `slant_delay_m/5` gives no delay for another reason than its size, where a point that is
    used has no GIVE variance, or where the variance is beyond the range of a double. With
    `:rtklib_age_scaled` a point without a GIVE variance adds nothing instead. `:do229`, the
    default, does not depend on the epoch.
    """
    @spec slant_variance_m2(
            t(),
            {number(), number(), number()},
            number(),
            number(),
            number(),
            SBAS.epoch()
          ) :: {:ok, float() | nil} | {:error, term()}
    def slant_variance_m2(grid, receiver_deg, elevation_deg, azimuth_deg, frequency_hz, epoch) do
      with {:ok, %__MODULE__{handle: handle}} <- Terms.struct_of(grid, __MODULE__, fn _ -> :invalid_input end),
           {:ok, receiver} <- Numbers.finite_vec3(receiver_deg, on_error: &num_error/1),
           {:ok, el} <- Numbers.finite_float(elevation_deg, on_error: &num_error/1),
           {:ok, az} <- Numbers.finite_float(azimuth_deg, on_error: &num_error/1),
           {:ok, freq} <- Numbers.finite_float(frequency_hz, on_error: &num_error/1),
           {:ok, t_j2000_s} <- epoch_seconds(epoch) do
        NIF.sbas_iono_grid_slant_variance_m2(handle, receiver, el, az, freq, t_j2000_s)
        |> NativeResult.wrap_value()
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_iono_grid_slant_variance_m2)
    end

    @doc """
    RTCA DO-229D slant ionospheric delay variance in m² independent of grid age and of the
    variance model of the grid.

    The grid points and weights are those of `slant_delay_m/5`. `{:ok, nil}` where
    `slant_delay_m/5` gives no delay for another reason than its size, where a point that is
    used has no GIVE variance, or where the variance is beyond the range of a double.
    """
    @spec slant_variance_do229_m2(t(), {number(), number(), number()}, number(), number(), number()) ::
            {:ok, float() | nil} | {:error, term()}
    def slant_variance_do229_m2(grid, receiver_deg, elevation_deg, azimuth_deg, frequency_hz) do
      with {:ok, %__MODULE__{handle: handle}} <- Terms.struct_of(grid, __MODULE__, fn _ -> :invalid_input end),
           {:ok, receiver} <- Numbers.finite_vec3(receiver_deg, on_error: &num_error/1),
           {:ok, el} <- Numbers.finite_float(elevation_deg, on_error: &num_error/1),
           {:ok, az} <- Numbers.finite_float(azimuth_deg, on_error: &num_error/1),
           {:ok, freq} <- Numbers.finite_float(frequency_hz, on_error: &num_error/1) do
        NIF.sbas_iono_grid_slant_variance_do229_m2(handle, receiver, el, az, freq)
        |> NativeResult.wrap_value()
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_iono_grid_slant_variance_do229_m2)
    end

    @doc """
    Slant ionospheric delay variance in m² under an explicit variance `model`
    (`:rtklib_age_scaled` or `:do229`).

    The grid points, the weights and the cases without a variance are those of
    `slant_variance_m2/6`.
    """
    @spec slant_variance_m2_with_model(
            t(),
            {number(), number(), number()},
            number(),
            number(),
            number(),
            SBAS.epoch(),
            SBAS.iono_variance_model()
          ) :: {:ok, float() | nil} | {:error, term()}
    def slant_variance_m2_with_model(grid, receiver_deg, elevation_deg, azimuth_deg, frequency_hz, epoch, model) do
      with {:ok, %__MODULE__{handle: handle}} <- Terms.struct_of(grid, __MODULE__, fn _ -> :invalid_input end),
           {:ok, receiver} <- Numbers.finite_vec3(receiver_deg, on_error: &num_error/1),
           {:ok, el} <- Numbers.finite_float(elevation_deg, on_error: &num_error/1),
           {:ok, az} <- Numbers.finite_float(azimuth_deg, on_error: &num_error/1),
           {:ok, freq} <- Numbers.finite_float(frequency_hz, on_error: &num_error/1),
           {:ok, model} <- validate_variance_model(model),
           {:ok, t_j2000_s} <- epoch_seconds(epoch) do
        NIF.sbas_iono_grid_slant_variance_m2_with_model(handle, receiver, el, az, freq, t_j2000_s, model)
        |> NativeResult.wrap_value()
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_iono_grid_slant_variance_m2_with_model)
    end

    @doc false
    def validate_variance_model(model) do
      Terms.member(model, [:rtklib_age_scaled, :do229], fn _ -> {:invalid_option, :sbas_iono_variance_model} end)
    end

    defp num_error(:non_finite), do: :non_finite_input
    defp num_error(:overflow), do: :non_finite_input
    defp num_error(_), do: :invalid_input

    defp encode_igps(igps) do
      igps
      |> Enum.reduce_while({:ok, []}, fn igp, {:ok, acc} ->
        case encode_igp(igp) do
          {:ok, tuple} -> {:cont, {:ok, [tuple | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, tuples} -> {:ok, Enum.reverse(tuples)}
        {:error, _} = err -> err
      end
    end

    defp encode_igp({lat, lon, delay, give_var, t0}) do
      with {:ok, lat_f} <- Numbers.finite_float(lat, on_error: &num_error/1),
           {:ok, lon_f} <- Numbers.finite_float(lon, on_error: &num_error/1),
           {:ok, delay_f} <- Numbers.finite_float(delay, on_error: &num_error/1),
           {:ok, give_f} <- Numbers.optional_finite_float(give_var, on_error: &num_error/1),
           {:ok, t0_f} <- Numbers.finite_float(t0, on_error: &num_error/1) do
        {:ok, {lat_f, lon_f, delay_f, give_f, t0_f}}
      end
    end

    defp encode_igp(%{} = igp) do
      lat = Map.get(igp, :latitude_deg, Map.get(igp, :lat_deg))
      lon = Map.get(igp, :longitude_deg, Map.get(igp, :lon_deg))
      delay = Map.get(igp, :vertical_delay_m)
      give_var = Map.get(igp, :give_variance_m2)
      t0 = Map.get(igp, :t0_j2000_s, 0.0)
      encode_igp({lat, lon, delay, give_var, t0})
    end

    defp encode_igp(_other), do: {:error, :invalid_input}

    defp epoch_seconds(value) when is_number(value), do: Numbers.finite_float(value, on_error: &num_error/1)
    defp epoch_seconds(value) when value in [:nan, :infinity, :neg_infinity], do: {:error, :non_finite_input}
    defp epoch_seconds(value), do: Time.epoch_to_j2000_seconds_fractional(value)
  end

  defmodule CorrectedEphemeris do
    @moduledoc """
    A broadcast ephemeris paired with an SBAS correction store, GEO satellite id,
    and mode, usable anywhere an ephemeris source is accepted.
    """

    use Sidereon.Validation.OptionKeys

    alias Sidereon.GNSS.SBAS

    @enforce_keys [:broadcast, :store, :geo_id]
    defstruct [:broadcast, :store, :geo_id, mode: :mixed]

    @type t :: %__MODULE__{
            broadcast: Broadcast.t(),
            store: SBAS.t(),
            geo_id: String.t(),
            mode: atom() | String.t()
          }

    @doc "Create a configured SBAS-corrected broadcast ephemeris source."
    @spec new(Broadcast.t(), SBAS.t(), String.t(), keyword()) :: t()
    @option_keys {[:mode], raise: true}
    def new(%Broadcast{} = broadcast, %SBAS{} = store, geo_id, opts \\ []) when is_binary(geo_id) and is_list(opts) do
      %__MODULE__{
        broadcast: broadcast,
        store: store,
        geo_id: geo_id,
        mode: Keyword.get(opts, :mode, :mixed)
      }
    end

    @doc """
    Evaluate SBAS-corrected ECEF position in metres and optional clock offset
    in seconds at `t_j2000_s` for the record selected at `selection_j2000_s`.
    """
    @spec try_position_optional_clock_selected_at_j2000_s(t(), String.t(), number(), number()) ::
            {:ok, EphemerisSource.optional_clock_state() | nil} | {:error, term()}
    def try_position_optional_clock_selected_at_j2000_s(%__MODULE__{} = source, sat_id, t_j2000_s, selection_j2000_s) do
      EphemerisSource.try_position_optional_clock_selected_at_j2000_s(
        source,
        sat_id,
        t_j2000_s,
        selection_j2000_s
      )
    end
  end

  @doc false
  @spec corrected_ephemeris_nif_term(CorrectedEphemeris.t()) :: {:ok, tuple()} | {:error, term()}
  def corrected_ephemeris_nif_term(%CorrectedEphemeris{
        broadcast: %Broadcast{handle: broadcast},
        store: %__MODULE__{handle: store},
        geo_id: geo_id,
        mode: mode
      })
      when is_reference(broadcast) and is_reference(store) and is_binary(geo_id) do
    if mode in [:mixed, :mixed_augmentation, :sbas_only] or is_binary(mode) do
      {:ok, {:sbas, broadcast, store, geo_id, mode_name(mode)}}
    else
      {:error, :invalid_sbas_mode}
    end
  end

  def corrected_ephemeris_nif_term(%CorrectedEphemeris{}), do: {:error, :invalid_source}

  defmodule Message do
    @moduledoc """
    Decoded SBAS message.

    `:message_type` and `:preamble` are the raw wire values. `:payload` contains
    decoded fields in SBAS wire units, for example PRC values, UDREI values,
    masks, long-term records, or IGP delay entries depending on `:kind`.

    `Sidereon.GNSS.SBAS.encode/2` writes a message from `:kind`, `:message_type`, `:preamble`
    and `:payload`. A payload made by hand states the fields of its kind and leaves out the
    others:

    | `:kind` | `:message_type` | Fields of `:payload` |
    | --- | --- | --- |
    | `:do_not_use`, `:network_time`, `:geo_almanac` | 0, 12, 17 | `:data` |
    | `:prn_mask` | 1 | `:iodp`, `:mask` (210 booleans) |
    | `:fast_corrections` | 2 to 5 | `:iodf`, `:iodp`, `:prc` and `:udrei` (13 each) |
    | `:integrity` | 6 | `:iodf_by_block` (4), `:udrei` (51) |
    | `:fast_degradation` | 7 | `:system_latency_s`, `:iodp`, `:ai` (51) |
    | `:geo_nav` | 9 | `:time_of_day_s`, `:ura`, the position, rates and accelerations, `:a_gf0_s`, `:a_gf1_s_s` |
    | `:igp_mask` | 18 | `:band_number`, `:iodi`, `:mask` (201 booleans) |
    | `:mixed_corrections` | 24 | `:mixed_fast`, `:long_term` |
    | `:long_term_corrections` | 25 | `:halves` (2) |
    | `:iono_delays` | 26 | `:band_number`, `:block_id`, `:iodi`, `:entries` (15) |
    | `:unsupported` | another | `:data` |

    `:data` is the field of 212 bits as 27 bytes. `:reserved` holds the reserved bits of a
    part as `{value, width}` in their order, and is stated where a part has some: the widths
    are 2 for `:fast_degradation`, 8 for `:geo_nav`, 4 and 1 for `:igp_mask`, 7 for
    `:iono_delays`, 4 for `:mixed_fast` and 1 for a long-term half of velocity code 0. `:details` is a text for reading and is not
    written.
    """

    @enforce_keys [:kind, :message_type, :preamble, :payload]
    defstruct [:kind, :message_type, :preamble, :details, :payload]

    @type t :: %__MODULE__{
            kind: atom() | String.t(),
            message_type: integer(),
            preamble: integer(),
            details: String.t() | nil,
            payload: map()
          }
  end

  defmodule LogBlock do
    @moduledoc """
    One SBAS log block with decoded message metadata.

    `declared_message_type` is the message type the record's own field states
    (the EMS message-type field, or the fourth header field of an RTKLIB
    record), `nil` for an eight-field comma line, which carries none.
    `pad_bits` holds the six bits completing the last byte of the block, as
    read.
    """
    @enforce_keys [:satellite_id, :epoch_scale, :week, :tow_s, :form, :bytes, :message]
    defstruct [
      :satellite_id,
      :epoch_scale,
      :week,
      :tow_s,
      :form,
      :bytes,
      :declared_message_type,
      :pad_bits,
      :message
    ]

    @type t :: %__MODULE__{
            satellite_id: String.t(),
            epoch_scale: String.t(),
            week: integer(),
            tow_s: float(),
            form: String.t(),
            bytes: [byte()],
            declared_message_type: 0..63 | nil,
            pad_bits: 0..63,
            message: Message.t()
          }
  end

  defmodule Log do
    @moduledoc """
    Everything an EMS or RTKLIB SBAS log reader read. Each input line appears
    exactly once: as a block, a skipped line or a refused line.

      * `blocks` - records in input order;
      * `skipped_lines` - `{line, kind}` for each line read as no record,
        `kind` being `:blank`, `:comment` or `:non_record`;
      * `refused_lines` - `{line, reason}` for each record line left unread
        while the rest of the log was read: `{:ambiguous_week, week}` for a
        NovAtel OEM3 week below 1024 read without a reference week, or
        `{:checksum_mismatch, written | nil, computed}` for a NovAtel line
        whose checksum differs;
      * `departures` - `{line, departure}` read under `:lenient`.
    """
    alias Sidereon.GNSS.SBAS
    alias Sidereon.GNSS.SBAS.LogBlock

    @enforce_keys [:blocks, :skipped_lines, :refused_lines, :departures]
    defstruct [:blocks, :skipped_lines, :refused_lines, :departures]

    @type t :: %__MODULE__{
            blocks: [LogBlock.t()],
            skipped_lines: [{pos_integer(), :blank | :comment | :non_record}],
            refused_lines: [{pos_integer(), tuple()}],
            departures: [{pos_integer(), SBAS.departure()}]
          }
  end

  defmodule ProtectionRow do
    @moduledoc """
    One satellite row in an SBAS protection-level geometry snapshot.

    `:line_of_sight` is an ECEF receiver-to-satellite unit vector, and
    `:elevation_rad` is the receiver elevation angle in radians.
    """

    @enforce_keys [:id, :line_of_sight, :system, :elevation_rad]
    defstruct [:id, :line_of_sight, :system, :elevation_rad]

    @type t :: %__MODULE__{
            id: String.t(),
            line_of_sight: {float(), float(), float()},
            system: String.t(),
            elevation_rad: float()
          }

    @doc """
    Build an SBAS protection geometry row.
    """
    @spec new(String.t(), {number(), number(), number()}, number(), atom() | String.t() | nil) :: t()
    def new(id, line_of_sight, elevation_rad, system \\ nil) do
      %__MODULE__{
        id: id,
        line_of_sight: line_of_sight,
        system: system || String.first(id),
        elevation_rad: elevation_rad / 1.0
      }
    end

    @doc false
    @spec to_nif_tuple(t()) :: {:ok, tuple()} | {:error, term()}
    def to_nif_tuple(%__MODULE__{id: id, line_of_sight: los, system: system, elevation_rad: elevation_rad}) do
      with {:ok, {e_x, e_y, e_z}} <- Types.normalize_ecef(los, :bad_line_of_sight),
           {:ok, system} <- ARAIM.system_letter(system) do
        {:ok, {id, {e_x, e_y, e_z}, system, elevation_rad / 1.0}}
      end
    end
  end

  defmodule ProtectionGeometry do
    @moduledoc """
    SBAS protection-level geometry.

    `:receiver` is `{lat_rad, lon_rad, height_m}`. `:clock_systems` is the
    ordered receiver-clock column list, encoded as GNSS system letters.
    """

    alias Sidereon.GNSS.SBAS.ProtectionRow

    @enforce_keys [:rows, :receiver, :clock_systems]
    defstruct [:rows, :receiver, :clock_systems]

    @type receiver :: {float(), float(), float()}
    @type t :: %__MODULE__{
            rows: [ProtectionRow.t()],
            receiver: receiver(),
            clock_systems: [String.t()]
          }

    @doc """
    Build an SBAS protection-level geometry snapshot.
    """
    @spec new([ProtectionRow.t()], {number(), number(), number()}, [atom() | String.t()]) :: t()
    def new(rows, {lat_rad, lon_rad, height_m}, clock_systems) when is_list(rows) and is_list(clock_systems) do
      %__MODULE__{
        rows: rows,
        receiver: {lat_rad / 1.0, lon_rad / 1.0, height_m / 1.0},
        clock_systems: clock_systems
      }
    end

    @doc false
    @spec to_nif_terms(t()) :: {:ok, {[tuple()], tuple(), [String.t()]}} | {:error, term()}
    def to_nif_terms(%__MODULE__{rows: rows, receiver: receiver, clock_systems: clock_systems}) do
      with {:ok, row_terms} <- rows(rows),
           {:ok, clock_terms} <- systems(clock_systems) do
        {:ok, {row_terms, receiver, clock_terms}}
      end
    end

    defp rows(rows) do
      rows
      |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
        case ProtectionRow.to_nif_tuple(row) do
          {:ok, tuple} -> {:cont, {:ok, [tuple | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, values} -> {:ok, Enum.reverse(values)}
        {:error, _} = err -> err
      end
    end

    defp systems(clock_systems) do
      clock_systems
      |> Enum.reduce_while({:ok, []}, fn system, {:ok, acc} ->
        case ARAIM.system_letter(system) do
          {:ok, letter} -> {:cont, {:ok, [letter | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, values} -> {:ok, Enum.reverse(values)}
        {:error, _} = err -> err
      end
    end
  end

  defmodule SbasKMultipliers do
    @moduledoc """
    SBAS protection-level multipliers.
    """

    @enforce_keys [:k_h, :k_v]
    defstruct [:k_h, :k_v]

    @type t :: %__MODULE__{k_h: float(), k_v: float()}

    @doc """
    Build SBAS protection-level multipliers.
    """
    @spec new(number(), number()) :: t()
    def new(k_h, k_v), do: %__MODULE__{k_h: k_h / 1.0, k_v: k_v / 1.0}

    @doc """
    Return the precision-approach SBAS multipliers.
    """
    @spec precision_approach() :: t()
    def precision_approach do
      {k_h, k_v} = NIF.sbas_pl_k_precision_approach()
      new(k_h, k_v)
    end

    @doc """
    Return the en-route through non-precision-approach SBAS multipliers.
    """
    @spec en_route_npa() :: t()
    def en_route_npa do
      {k_h, k_v} = NIF.sbas_pl_k_en_route_npa()
      new(k_h, k_v)
    end

    @doc false
    @spec to_nif_tuple(t()) :: tuple()
    def to_nif_tuple(%__MODULE__{} = k), do: {k.k_h, k.k_v}
  end

  defmodule SbasProtection do
    @moduledoc """
    SBAS protection-level output for one geometry snapshot.
    """

    @enforce_keys [:hpl_m, :vpl_m, :d_major_m, :sigma_u_m, :d_east_m, :d_north_m, :d_en_m2]
    defstruct [:hpl_m, :vpl_m, :d_major_m, :sigma_u_m, :d_east_m, :d_north_m, :d_en_m2]

    @type t :: %__MODULE__{
            hpl_m: float(),
            vpl_m: float(),
            d_major_m: float(),
            sigma_u_m: float(),
            d_east_m: float(),
            d_north_m: float(),
            d_en_m2: float()
          }
  end

  defmodule SbasSisError do
    @moduledoc """
    One satellite's SBAS one-sigma range-error budget.
    """

    @enforce_keys [:id, :sigma_flt_m, :sigma_uire_m, :sigma_air_m, :sigma_tropo_m]
    defstruct [:id, :sigma_flt_m, :sigma_uire_m, :sigma_air_m, :sigma_tropo_m]

    @type t :: %__MODULE__{
            id: String.t(),
            sigma_flt_m: float(),
            sigma_uire_m: float(),
            sigma_air_m: float(),
            sigma_tropo_m: float()
          }

    @doc """
    Build an SBAS satellite range-error row.
    """
    @spec new(String.t(), number(), number(), number(), number()) :: t()
    def new(id, sigma_flt_m, sigma_uire_m, sigma_air_m, sigma_tropo_m) do
      %__MODULE__{
        id: id,
        sigma_flt_m: sigma_flt_m / 1.0,
        sigma_uire_m: sigma_uire_m / 1.0,
        sigma_air_m: sigma_air_m / 1.0,
        sigma_tropo_m: sigma_tropo_m / 1.0
      }
    end

    @doc false
    @spec to_nif_tuple(t()) :: tuple()
    def to_nif_tuple(%__MODULE__{} = row) do
      {row.id, row.sigma_flt_m, row.sigma_uire_m, row.sigma_air_m, row.sigma_tropo_m}
    end
  end

  defmodule AirborneModel do
    @moduledoc """
    SBAS airborne receiver and multipath contribution model.
    """

    @enforce_keys [:sigma_noise_divergence_m]
    defstruct [:sigma_noise_divergence_m]

    @type t :: %__MODULE__{sigma_noise_divergence_m: float()}

    @doc """
    Build an airborne receiver model from its receiver noise term.
    """
    @spec new(number()) :: t()
    def new(sigma_noise_divergence_m) do
      %__MODULE__{sigma_noise_divergence_m: sigma_noise_divergence_m / 1.0}
    end

    @doc """
    Return the core default airborne receiver model.
    """
    @spec aad_a() :: t()
    def aad_a, do: new(NIF.sbas_pl_airborne_aad_a())

    @doc false
    @spec to_nif_term(t()) :: float()
    def to_nif_term(%__MODULE__{} = model), do: model.sigma_noise_divergence_m
  end

  defmodule DegradationParams do
    @moduledoc """
    Degradation terms of DO-229 for the SBAS error model, which the caller supplies. They
    are not derived from the correction store.

    `:eps_fc_m` follows from message type 7, the other `eps` terms from type 10,
    `:delta_udre` from type 27 or 28, and `:rss_udre` from type 10. The sigma of the fast
    and long-term corrections is
    `delta_udre * sigma_udre + eps_fc_m + eps_rrc_m + eps_ltc_m + eps_er_m` with `:rss_udre`
    false, and the root sum square of the same five terms with it true.

    `new/0` is the case without degradation parameters, 8 m on the UDRE sigma; `none/0`
    states that every term is zero.

    `:delta_udre` has to be positive, the other terms non-negative, all finite.
    `Sidereon.GNSS.SBAS.sigma_flt_m/2` and
    `Sidereon.GNSS.SBAS.SbasErrorModel.from_store/6` return
    `{:error, {:invalid_field, :degradation}}` for other terms.

    Fields:

      * `:delta_udre` - factor of the UDRE sigma from message type 27 or 28, 1 without
        either message.
      * `:eps_fc_m`, `:eps_rrc_m`, `:eps_ltc_m`, `:eps_er_m` - degradation terms of the
        fast, range-rate and long-term corrections and for en-route flight, in metres.
      * `:eps_iono_m` - ionospheric degradation term in metres. It is added to the GIVE
        sigma of each grid point before the interpolation and the obliquity factor, as
        DO-229 does with `RSS_iono` 0; with `RSS_iono` 1 the result is an upper bound.
      * `:rss_udre` - true when the UDRE sigma and its degradation terms are combined by
        root sum square, false when they are added.
    """

    use Sidereon.Validation.OptionKeys

    @enforce_keys [:delta_udre, :eps_fc_m, :eps_rrc_m, :eps_ltc_m, :eps_er_m, :eps_iono_m, :rss_udre]
    defstruct [:delta_udre, :eps_fc_m, :eps_rrc_m, :eps_ltc_m, :eps_er_m, :eps_iono_m, :rss_udre]

    @type t :: %__MODULE__{
            delta_udre: float(),
            eps_fc_m: float(),
            eps_rrc_m: float(),
            eps_ltc_m: float(),
            eps_er_m: float(),
            eps_iono_m: float(),
            rss_udre: boolean()
          }

    @doc """
    Build SBAS degradation parameters from options, the fields of this struct.

    An omitted option has the default, the case in which the degradation parameters are not
    applied: 8 m are added to the UDRE sigma, as ICAO Annex 10 (Volume I, Appendix B,
    3.5.5.6.2) does for a receiver that applies the corrections without them. `:eps_fc_m` is
    8, the other terms are zero, `:delta_udre` is 1 and `:rss_udre` false.

    A caller who computes the terms sets all of them, `:eps_fc_m` too. The 8 m stand in
    `:eps_fc_m` and are used with `:rss_udre` true as well, as one term of the root sum
    square, which the Annex does not provide for. If you set `:rss_udre` or any term, set
    `:eps_fc_m` as well.
    """
    @spec new(keyword()) :: t()
    @option_keys {[:delta_udre, :eps_er_m, :eps_fc_m, :eps_iono_m, :eps_ltc_m, :eps_rrc_m, :rss_udre], raise: true}
    def new(opts \\ []) when is_list(opts) do
      defaults = of_nif_tuple(NIF.sbas_pl_degradation_default())

      %__MODULE__{
        delta_udre: Keyword.get(opts, :delta_udre, defaults.delta_udre) / 1.0,
        eps_fc_m: Keyword.get(opts, :eps_fc_m, defaults.eps_fc_m) / 1.0,
        eps_rrc_m: Keyword.get(opts, :eps_rrc_m, defaults.eps_rrc_m) / 1.0,
        eps_ltc_m: Keyword.get(opts, :eps_ltc_m, defaults.eps_ltc_m) / 1.0,
        eps_er_m: Keyword.get(opts, :eps_er_m, defaults.eps_er_m) / 1.0,
        eps_iono_m: Keyword.get(opts, :eps_iono_m, defaults.eps_iono_m) / 1.0,
        rss_udre: Keyword.get(opts, :rss_udre, defaults.rss_udre)
      }
    end

    @doc """
    Every term zero and `:delta_udre` 1: the explicit statement that the caller knows the
    terms, and that they are zero. Without any knowledge of the terms take `new/0`, which
    adds 8 m.
    """
    @spec none() :: t()
    def none, do: of_nif_tuple(NIF.sbas_pl_degradation_none())

    defp of_nif_tuple({delta_udre, eps_fc_m, eps_rrc_m, eps_ltc_m, eps_er_m, eps_iono_m, rss_udre}) do
      %__MODULE__{
        delta_udre: delta_udre,
        eps_fc_m: eps_fc_m,
        eps_rrc_m: eps_rrc_m,
        eps_ltc_m: eps_ltc_m,
        eps_er_m: eps_er_m,
        eps_iono_m: eps_iono_m,
        rss_udre: rss_udre
      }
    end

    @doc false
    @spec to_nif_tuple(t()) :: {:ok, tuple()} | {:error, {:invalid_field, :degradation}}
    def to_nif_tuple(%__MODULE__{rss_udre: rss_udre} = params) do
      terms = [
        params.delta_udre,
        params.eps_fc_m,
        params.eps_rrc_m,
        params.eps_ltc_m,
        params.eps_er_m,
        params.eps_iono_m
      ]

      with true <- is_boolean(rss_udre),
           {:ok, terms} <- Numbers.finite_float_list(terms),
           tuple = List.to_tuple(terms ++ [rss_udre]),
           true <- NIF.sbas_pl_degradation_is_valid(tuple) do
        {:ok, tuple}
      else
        _invalid -> {:error, {:invalid_field, :degradation}}
      end
    end
  end

  defmodule SbasErrorModel do
    @moduledoc """
    Index-aligned SBAS range-error model for protection-level geometry rows.
    """

    alias Sidereon.GNSS.SBAS.AirborneModel
    alias Sidereon.GNSS.SBAS.DegradationParams
    alias Sidereon.GNSS.SBAS.ProtectionGeometry
    alias Sidereon.GNSS.SBAS.SbasSisError
    alias Sidereon.NIF
    alias Sidereon.NifCall

    @enforce_keys [:rows]
    defstruct [:rows]

    @type t :: %__MODULE__{rows: [SbasSisError.t()]}

    @doc """
    Build an SBAS error model from supplied per-satellite rows.
    """
    @spec new([SbasSisError.t()]) :: t()
    def new(rows) when is_list(rows), do: %__MODULE__{rows: rows}

    @doc """
    Build an SBAS error model from a decoded SBAS correction store.

    The ionospheric sigma comes from the grid points and weights of
    `Sidereon.GNSS.SBAS.IonoGrid.slant_delay_m/5`, with `:eps_iono_m` added to the GIVE
    sigma of each point first, times the obliquity factor at the height of the receiver.
    That of a GLONASS satellite is multiplied by 1.0384, the squared ratio of the highest
    GLONASS L1 carrier, 1605.375 MHz, to that of GPS, since the store does not hold the
    channel.

    `{:error, :invalid_error_model}` when a satellite has no fresh fast correction, is not
    monitored or not to be used, or has no GIVE variance at its pierce point, for example
    where a selected grid point is "do not use".

    Without `degradation` it is `Sidereon.GNSS.SBAS.DegradationParams.new/0`, which adds 8 m
    to the UDRE sigma. Invalid terms return `{:error, {:invalid_field, :degradation}}`.
    """
    @spec from_store(
            SBAS.t(),
            String.t(),
            ProtectionGeometry.t(),
            AirborneModel.t(),
            SBAS.epoch(),
            DegradationParams.t()
          ) :: {:ok, t()} | {:error, term()}
    def from_store(
          %SBAS{handle: handle},
          geo_id,
          %ProtectionGeometry{} = geometry,
          %AirborneModel{} = airborne,
          epoch,
          %DegradationParams{} = degradation \\ DegradationParams.new()
        ) do
      with {:ok, degradation} <- DegradationParams.to_nif_tuple(degradation),
           {:ok, {rows, receiver, clock_systems}} <- ProtectionGeometry.to_nif_terms(geometry),
           {:ok, epoch_j2000_s} <- epoch_seconds(epoch) do
        case NIF.sbas_pl_error_model_from_store(
               handle,
               geo_id,
               rows,
               receiver,
               clock_systems,
               AirborneModel.to_nif_term(airborne),
               epoch_j2000_s,
               degradation
             ) do
          {:ok, terms} -> {:ok, new(Enum.map(terms, &sis_error/1))}
          {:error, _reason} = err -> err
        end
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_pl_error_model_from_store)
    end

    @doc false
    @spec to_nif_rows(t()) :: [tuple()]
    def to_nif_rows(%__MODULE__{rows: rows}), do: Enum.map(rows, &SbasSisError.to_nif_tuple/1)

    defp epoch_seconds(value) when is_number(value), do: {:ok, value / 1.0}
    defp epoch_seconds(value), do: Time.epoch_to_j2000_seconds_fractional(value)

    defp sis_error(fields) do
      %SbasSisError{
        id: fields.id,
        sigma_flt_m: fields.sigma_flt_m,
        sigma_uire_m: fields.sigma_uire_m,
        sigma_air_m: fields.sigma_air_m,
        sigma_tropo_m: fields.sigma_tropo_m
      }
    end
  end

  defmodule SbasPlError do
    @moduledoc """
    SBAS protection-level error reasons.
    """

    @type t ::
            :insufficient_geometry
            | :numerical_failure
            | :invalid_error_model
            | {:ut1_outside_coverage, :before_coverage | :after_coverage}
            | term()
  end

  @doc """
  Compute SBAS horizontal and vertical protection levels.

  The error model supplies one range-error budget per geometry row. Returned
  values are meters except `:d_en_m2`, which is square meters.
  """
  @spec sbas_protection_levels(ProtectionGeometry.t(), SbasErrorModel.t(), SbasKMultipliers.t()) ::
          {:ok, SbasProtection.t()} | {:error, SbasPlError.t() | Sidereon.argument_error()}
  def sbas_protection_levels(
        %ProtectionGeometry{} = geometry,
        %SbasErrorModel{} = error_model,
        %SbasKMultipliers{} = k \\ SbasKMultipliers.precision_approach()
      ) do
    with {:ok, {rows, receiver, clock_systems}} <- ProtectionGeometry.to_nif_terms(geometry) do
      case NIF.sbas_pl_protection_levels(
             rows,
             receiver,
             clock_systems,
             SbasErrorModel.to_nif_rows(error_model),
             SbasKMultipliers.to_nif_tuple(k)
           ) do
        {:ok, fields} -> {:ok, sbas_protection(fields)}
        {:error, _reason} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_pl_protection_levels)
  end

  @doc """
  Decode one 250-bit framed or 226-bit body SBAS message under the strict
  policy, which refuses a preamble other than `0x53`, `0x9A` and `0xC6`.
  """
  @spec decode(binary(), atom() | String.t()) :: {:ok, Message.t()} | {:error, error()}
  def decode(bytes, form \\ :body_226) when is_binary(bytes) do
    case NIF.sbas_decode(bytes, form_name(form), "strict") do
      {:ok, {fields, _pad_bits, []}} -> {:ok, message_struct(fields)}
      {:error, _} = err -> err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_decode)
  end

  @doc """
  Encode a typed SBAS message, such as one of `decode/2`.

  Returns `{:ok, bytes, departures}`. A decoded message gives the bytes that it was read
  from when `:form` and `:pad_bits` are those of the block. A field that the message does
  not have or that does not fit is refused: `{:error, {:missing_field, key}}`,
  `{:error, {:invalid_field, key}}`, or `{:error, {:sbas_encode_error, fields}}` with the
  field, its value and its width.

  Options:

    * `:form` - `:body_226` (the default) or `:framed_250`, which adds the CRC
    * `:pad_bits` - the six bits after the last one, zero by default
    * `:policy` - `:strict` (the default) refuses a preamble that SBAS does not have,
      `:lenient` writes it and lists it as a departure
  """
  @spec encode(Message.t(), keyword()) :: {:ok, binary(), [departure()]} | {:error, error() | {atom(), atom()}}
  @option_keys [:form, :pad_bits, :policy]
  def encode(message, opts \\ [])

  def encode(%Message{payload: %{} = payload} = message, opts) do
    with {:ok, kind} <- message_kind(message.kind),
         {:ok, type} <- message_field(message.message_type, 0..63, :message_type),
         {:ok, preamble} <- message_field(message.preamble, 0..255, :preamble),
         {:ok, pad_bits} <- pad_bits(Keyword.get(opts, :pad_bits, 0)),
         {:ok, payload} <- wire_payload(payload) do
      form = form_name(Keyword.get(opts, :form, :body_226))
      policy = policy_name(Keyword.get(opts, :policy, :strict))

      case NIF.sbas_encode(kind, type, preamble, payload, form, pad_bits, policy) do
        {:ok, {bytes, departures}} -> {:ok, :erlang.list_to_binary(bytes), departures}
        {:error, {kind, field}} when kind in [:missing_field, :invalid_field] -> {:error, {kind, field_atom(field)}}
        {:error, _reason} = error -> error
      end
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :sbas_encode)
  end

  def encode(_message, _opts), do: {:error, :invalid_input}

  defp message_kind(kind) when kind in @message_kinds, do: {:ok, Atom.to_string(kind)}
  defp message_kind(_kind), do: {:error, {:invalid_field, :kind}}

  defp message_field(value, range, key) do
    if is_integer(value) and value in range, do: {:ok, value}, else: {:error, {:invalid_field, key}}
  end

  defp pad_bits(bits) when is_integer(bits) and bits in 0..63, do: {:ok, bits}
  defp pad_bits(_bits), do: {:error, {:invalid_option, :pad_bits}}

  # The payload with every field that the native side reads, `nil` where it states none.
  defp wire_payload(payload) do
    with {:ok, payload} <- wire_fields(payload, @payload_fields, reserved: []),
         :ok <- wire_bytes(payload.data, :data),
         {:ok, fast} <- wire_part(payload.mixed_fast, @mixed_fast_fields),
         {:ok, half} <- wire_half(payload.long_term),
         {:ok, halves} <- wire_parts(payload.halves, &wire_half/1),
         {:ok, entries} <- wire_parts(payload.entries, &wire_part(&1, @igp_delay_fields)),
         do: {:ok, %{payload | mixed_fast: fast, long_term: half, halves: halves, entries: entries}}
  end

  # Refuses a list that is improper or has an entry that is no byte. Another term is left to
  # the native side.
  defp wire_bytes([byte | rest], field) when is_integer(byte) and byte in 0..255, do: wire_tail(rest, field)
  defp wire_bytes([_ | _], field), do: {:error, {:invalid_field, field}}
  defp wire_bytes(_other, _field), do: :ok

  defp wire_tail([byte | rest], field) when is_integer(byte) and byte in 0..255, do: wire_tail(rest, field)
  defp wire_tail([], _field), do: :ok
  defp wire_tail(_other, field), do: {:error, {:invalid_field, field}}

  defp wire_half(half) do
    with {:ok, %{records: records} = half} <- wire_part(half, @long_half_fields),
         {:ok, records} <- wire_parts(records, &wire_part(&1, @long_record_fields)),
         do: {:ok, %{half | records: records}}
  end

  defp wire_parts(nil, _wire), do: {:ok, nil}

  defp wire_parts(parts, wire) when is_list(parts) do
    Enum.reduce_while(Enum.reverse(parts), {:ok, []}, fn part, {:ok, acc} ->
      case wire.(part) do
        {:ok, nil} -> {:halt, {:error, {:invalid_field, :payload}}}
        {:ok, part} -> {:cont, {:ok, [part | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  defp wire_parts(_parts, _wire), do: {:error, {:invalid_field, :payload}}

  # A part states each of its fields but the reserved bits and the time of day.
  defp wire_part(nil, _fields), do: {:ok, nil}

  defp wire_part(part, fields) do
    with {:ok, part} <- wire_fields(part, fields, reserved: []) do
      missing = Enum.find(fields, &(is_nil(part[&1]) and &1 != :time_of_day_s))
      if missing, do: {:error, {:missing_field, missing}}, else: {:ok, part}
    end
  end

  defp wire_fields(%{} = stated, fields, defaults) do
    case Enum.find(Map.keys(stated), &(&1 not in fields)) do
      nil ->
        stated = Map.reject(stated, fn {_key, value} -> is_nil(value) end)
        empty = Map.new(fields, &{&1, defaults[&1]})
        {:ok, Map.merge(empty, stated)}

      unknown ->
        {:error, {:invalid_field, unknown}}
    end
  end

  defp wire_fields(_stated, _fields, _defaults), do: {:error, {:invalid_field, :payload}}

  # The native side names the fields of the lists above.
  defp field_atom(name), do: String.to_existing_atom(name)

  @doc """
  Encode a raw unsupported SBAS payload.

  `data` must hold the 27-byte 212-bit payload. Options select `:form`
  (`:body_226` by default), `:policy` (`:strict` by default), and `:pad_bits`
  (zero by default). Strict mode returns typed `:sbas_encode_error` fields for
  encoder refusals; lenient mode reports an unrecognized preamble as a departure.
  """
  @spec encode_unsupported(0..63, 0..255, binary(), keyword()) ::
          {:ok, binary(), [departure()]} | {:error, error()}
  @option_keys [:form, :pad_bits, :policy]
  def encode_unsupported(message_type, preamble, data, opts \\ [])

  def encode_unsupported(message_type, preamble, data, opts)
      when is_integer(message_type) and message_type in 0..63 and is_integer(preamble) and preamble in 0..255 and
             is_binary(data) and is_list(opts) do
    form = Keyword.get(opts, :form, :body_226)
    policy = Keyword.get(opts, :policy, :strict)
    pad_bits = Keyword.get(opts, :pad_bits, 0)

    if is_integer(pad_bits) and pad_bits in 0..63 do
      case NIF.sbas_encode_unsupported(
             preamble,
             message_type,
             data,
             form_name(form),
             pad_bits,
             policy_name(policy)
           ) do
        {:ok, {bytes, departures}} -> {:ok, bytes, departures}
        {:error, _} = error -> error
      end
    else
      {:error, :invalid_input}
    end
  rescue
    error in [ArgumentError, ErlangError] ->
      NifCall.error(error, __STACKTRACE__, :sbas_encode_unsupported)
  end

  def encode_unsupported(_message_type, _preamble, _data, _opts), do: {:error, :invalid_input}

  @doc """
  Decode one SBAS block under `policy`.

  Returns `{:ok, message, %{pad_bits: bits, departures: departures}}`:
  `pad_bits` are the six bits completing the last byte, as read, and
  `departures` those read under `:lenient` (a preamble other than the three
  SBAS values, as `{:unrecognized_preamble, preamble}`). A length or CRC
  failure is refused under both policies.
  """
  @spec decode_with_policy(binary(), atom() | String.t(), policy()) ::
          {:ok, Message.t(), %{pad_bits: 0..63, departures: [departure()]}} | {:error, error()}
  def decode_with_policy(bytes, form, policy) when is_binary(bytes) do
    case NIF.sbas_decode(bytes, form_name(form), policy_name(policy)) do
      {:ok, {fields, pad_bits, departures}} ->
        {:ok, message_struct(fields), %{pad_bits: pad_bits, departures: departures}}

      {:error, _} = err ->
        err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_decode)
  end

  @doc "Decode one 250-bit framed or 226-bit body SBAS message or raise."
  @spec decode!(binary(), atom() | String.t()) :: Message.t()
  def decode!(bytes, form \\ :body_226), do: bang(decode(bytes, form))

  @doc """
  Parse ESA EMS-style SBAS log lines under the strict policy.

  Returns `{:error, reason}` for a record line the log reader would refuse or
  leave unread; `parse_ems_log/2` reads the rest of such a log and reports it.
  """
  @spec parse_ems(String.t()) :: {:ok, [LogBlock.t()]} | {:error, term()}
  def parse_ems(text) when is_binary(text), do: blocks_result(NIF.sbas_parse_ems(text))

  @doc "Parse ESA EMS-style SBAS log lines or raise."
  @spec parse_ems!(String.t()) :: [LogBlock.t()]
  def parse_ems!(text), do: bang(parse_ems(text))

  @doc """
  Parse RTKLIB SBAS log lines under the strict policy; errors as `parse_ems/1`.
  """
  @spec parse_rtklib(String.t()) :: {:ok, [LogBlock.t()]} | {:error, term()}
  def parse_rtklib(text) when is_binary(text), do: blocks_result(NIF.sbas_parse_rtklib(text))

  defp blocks_result({:error, _} = err), do: err
  defp blocks_result(blocks) when is_list(blocks), do: {:ok, Enum.map(blocks, &block_struct/1)}

  @doc "Parse RTKLIB SBAS log lines or raise."
  @spec parse_rtklib!(String.t()) :: [LogBlock.t()]
  def parse_rtklib!(text), do: bang(parse_rtklib(text))

  @doc """
  Read an EMS log, keeping every line's disposition; see `Sidereon.GNSS.SBAS.Log`.

  Options: `:policy` (`:strict` by default; `:lenient` reads a record whose
  declared message type differs from the type its message carries and
  reports it) and `:reference_week` (a full GPS week near the log's time,
  which resolves a NovAtel OEM3 10-bit week).
  """
  @spec parse_ems_log(String.t(), keyword()) :: {:ok, Log.t()} | {:error, term()}
  @option_keys [:policy, :reference_week]
  def parse_ems_log(text, opts \\ []) when is_binary(text), do: parse_log(:sbas_parse_ems_log, text, opts)

  @doc """
  Read an RTKLIB SBAS log, keeping every line's disposition; options as
  `parse_ems_log/2`.
  """
  @spec parse_rtklib_log(String.t(), keyword()) :: {:ok, Log.t()} | {:error, term()}
  @option_keys [:policy, :reference_week]
  def parse_rtklib_log(text, opts \\ []) when is_binary(text), do: parse_log(:sbas_parse_rtklib_log, text, opts)

  defp parse_log(fun, text, opts) do
    policy = policy_name(Keyword.get(opts, :policy, :strict))

    case apply(NIF, fun, [text, policy, Keyword.get(opts, :reference_week)]) do
      {:ok, {blocks, skipped, refused, departures}} ->
        {:ok,
         %SBAS.Log{
           blocks: Enum.map(blocks, &block_struct/1),
           skipped_lines: Enum.map(skipped, fn {line, kind} -> {line, skipped_kind(kind)} end),
           refused_lines: refused,
           departures: departures
         }}

      {:error, _} = err ->
        err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, fun)
  end

  defp skipped_kind("blank"), do: :blank
  defp skipped_kind("comment"), do: :comment
  defp skipped_kind("non_record"), do: :non_record

  defp policy_name(:strict), do: "strict"
  defp policy_name(:lenient), do: "lenient"

  defp policy_name(other),
    do: raise(ArgumentError, "unknown SBAS policy #{inspect(other)}; expected :strict or :lenient")

  @doc "Create an empty correction store."
  @spec new(keyword()) :: t()
  @option_keys {[:allow_partial, :max_staleness_s], raise: true}
  def new(opts \\ []) do
    %__MODULE__{handle: NIF.sbas_store_new(max_staleness(opts), Keyword.get(opts, :allow_partial, false))}
  end

  @doc "Build a correction store from EMS log text."
  @option_keys [:allow_partial, :max_staleness_s]
  def store_from_ems(text, opts \\ []) when is_binary(text) do
    build_store(:sbas_store_from_ems, [text], opts)
  end

  def store_from_ems!(text, opts \\ []), do: bang(store_from_ems(text, opts))

  @doc "Build a correction store from RTKLIB SBAS log text."
  @option_keys [:allow_partial, :max_staleness_s]
  def store_from_rtklib(text, opts \\ []) when is_binary(text) do
    build_store(:sbas_store_from_rtklib, [text], opts)
  end

  def store_from_rtklib!(text, opts \\ []), do: bang(store_from_rtklib(text, opts))

  @doc """
  Build a correction store from decoded message tuples.

  The bytes of a message are a list of integers from 0 to 255. A list with another number
  gives `{:error, {:invalid_field, :bytes}}`.
  """
  @option_keys [:allow_partial, :max_staleness_s]
  def store_from_messages(messages, opts \\ []) when is_list(messages) do
    terms =
      Enum.map(messages, fn
        {bytes, form, geo, scale, week, tow_s} ->
          {bytes, form_name(form), geo, time_scale(scale), week, tow_s / 1.0}

        %{bytes: bytes, form: form, geo: geo, scale: scale, week: week, tow_s: tow_s} ->
          {bytes, form_name(form), geo, time_scale(scale), week, tow_s / 1.0}
      end)

    # The native function reads each byte and refuses a number that is none, but takes no
    # improper list. The lists are walked here only to name the fault of a refused call.
    if Enum.any?(terms, &(is_list(elem(&1, 0)) and List.improper?(elem(&1, 0)))) do
      {:error, {:invalid_field, :bytes}}
    else
      with {:error, _reason} = error <- build_store(:sbas_store_from_messages, [terms], opts),
           :ok <- Enum.find_value(terms, :ok, &with(:ok <- wire_bytes(elem(&1, 0), :bytes), do: nil)),
           do: error
    end
  end

  def store_from_messages!(messages, opts \\ []), do: bang(store_from_messages(messages, opts))

  @doc "Return ready SBAS GEO ids for an epoch."
  def ready_geos(%__MODULE__{handle: handle}, epoch) do
    with {:ok, t_j2000_s} <- epoch_seconds(epoch) do
      {:ok, NIF.sbas_ready_geos(handle, t_j2000_s)}
    end
  end

  def ready_geos!(store, epoch), do: bang(ready_geos(store, epoch))

  def fast(%__MODULE__{handle: handle}, geo_id, satellite_id), do: NIF.sbas_fast(handle, geo_id, satellite_id)
  def fast!(store, geo_id, satellite_id), do: bang(fast(store, geo_id, satellite_id))

  @doc """
  Count the corrections a source GEO addressed to active PRN-mask bits that name
  no satellite, per 1-based PRN mask number.

  The RTCA DO-229 mask numbers 1..37 are GPS, 38..61 GLONASS slots 1..24 and
  120..158 SBAS; any other active bit keeps its place among the active bits, so
  the corrections after it still reach their own satellites, and the
  corrections addressed to it are applied to no satellite and counted here.
  `geo_id` is the GEO's broadcast PRN token, such as `"S120"`, as
  `ready_geos/2` returns it. Returns `{:ok, %{mask_number => count}}`,
  `{:error, :not_found}` when the GEO has no partition in the store, or
  `{:error, reason}` for a GEO id that names no SBAS satellite.
  """
  @spec unassigned_mask_corrections(t(), String.t()) ::
          {:ok, %{pos_integer() => non_neg_integer()}} | {:error, term()}
  def unassigned_mask_corrections(%__MODULE__{handle: handle}, geo_id) when is_binary(geo_id) do
    case NIF.sbas_unassigned_mask_corrections(handle, geo_id) do
      {:ok, counts} -> {:ok, Map.new(counts)}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_unassigned_mask_corrections)
  end

  def unassigned_mask_corrections!(store, geo_id), do: bang(unassigned_mask_corrections(store, geo_id))

  def long_term(%__MODULE__{handle: handle}, geo_id, satellite_id), do: NIF.sbas_long_term(handle, geo_id, satellite_id)
  def long_term!(store, geo_id, satellite_id), do: bang(long_term(store, geo_id, satellite_id))

  def iono_grid(%__MODULE__{handle: handle}, geo_id), do: NIF.sbas_iono_grid(handle, geo_id)
  def iono_grid!(store, geo_id), do: bang(iono_grid(store, geo_id))

  @doc """
  The satellite of an SBAS broadcast PRN: `prn_to_satellite(120)` is `{:ok, "S20"}`.

  The PRNs 120 to 158 are the satellites `"S20"` to `"S58"` of RINEX and SP3. Another one
  returns `{:error, {:invalid_field, :prn}}`. The functions of this module that take the GEO
  of a store read it either way, `"S20"` or `"S120"`.
  """
  @spec prn_to_satellite(120..158) :: {:ok, String.t()} | {:error, {:invalid_field, :prn}}
  def prn_to_satellite(prn) do
    with {:ok, prn} <- Numbers.integer(prn, :u16),
         satellite when is_binary(satellite) <- NIF.sbas_satellite_of_prn(prn) do
      {:ok, satellite}
    else
      _none -> {:error, {:invalid_field, :prn}}
    end
  end

  @doc """
  The broadcast PRN of an SBAS satellite: `satellite_to_prn("S20")` is `{:ok, 120}`.

  A satellite without one, such as `"S01"` or `"G05"`, returns
  `{:error, {:invalid_field, :satellite_id}}`.
  """
  @spec satellite_to_prn(String.t()) :: {:ok, 120..158} | {:error, {:invalid_field, :satellite_id}}
  def satellite_to_prn(satellite_id) do
    case is_binary(satellite_id) && NIF.sbas_prn_of_satellite(satellite_id) do
      prn when is_integer(prn) -> {:ok, prn}
      _none -> {:error, {:invalid_field, :satellite_id}}
    end
  end

  @doc """
  The error of the fast and long-term corrections in metres, one sigma, for a UDREI and the
  degradation parameters, combined as `Sidereon.GNSS.SBAS.DegradationParams` says.

  Without `degradation` it is `Sidereon.GNSS.SBAS.DegradationParams.new/0`, which adds 8 m.

  `nil` for a UDREI without a variance: 14, not monitored, and 15, do not use.
  `{:error, {:invalid_field, :degradation}}` for invalid terms, whatever the UDREI:
  `:delta_udre` has to be positive, the other terms non-negative, all finite.
  `{:error, :numerical_failure}` where the sigma is beyond the range of a double.
  """
  @spec sigma_flt_m(0..15, DegradationParams.t()) ::
          float() | nil | {:error, {:invalid_field, :degradation} | :numerical_failure}
  def sigma_flt_m(udrei, %DegradationParams{} = degradation \\ DegradationParams.new()) do
    with {:ok, terms} <- DegradationParams.to_nif_tuple(degradation) do
      if udre_variance_m2_for_udrei(udrei) do
        {:ok, udrei} = Numbers.integer(udrei, :u8)
        NIF.sbas_pl_sigma_flt_m(udrei, terms) || {:error, :numerical_failure}
      end
    end
  end

  @doc """
  The error of the troposphere correction at an elevation in metres, one sigma (DO-229).

  The mapping function is stated for elevations of 5 degrees and more; a lower one is not
  refused, but its sigma is outside the range of the model.
  """
  @spec sigma_tropo_m(number()) :: float() | nil
  def sigma_tropo_m(elevation_rad), do: of_elevation(elevation_rad, &NIF.sbas_pl_sigma_tropo_m/1)

  @doc "The multipath error of an airborne receiver at an elevation in metres, one sigma (DO-229)."
  @spec sigma_air_multipath_m(number()) :: float() | nil
  def sigma_air_multipath_m(elevation_rad), do: of_elevation(elevation_rad, &NIF.sbas_pl_sigma_air_multipath_m/1)

  @doc """
  The factor from the vertical ionosphere delay to that at an elevation in radians, for a
  receiver of height zero below a shell of 350 km (DO-229).
  """
  @spec obliquity_factor(number()) :: float() | nil
  def obliquity_factor(elevation_rad), do: of_elevation(elevation_rad, &NIF.sbas_pl_obliquity_factor/1)

  defp of_elevation(elevation_rad, native) do
    case Numbers.finite_float(elevation_rad) do
      {:ok, elevation_rad} -> native.(elevation_rad)
      {:error, _reason} -> nil
    end
  end

  @doc "DO-229 GIVE variance in m² for a 4-bit GIVEI value (`0..15`), or `nil` when unmonitored."
  @spec give_variance_m2_for_givei(0..255) :: float() | nil
  def give_variance_m2_for_givei(givei) do
    case Numbers.integer(givei, :u8) do
      {:ok, v} -> NIF.sbas_give_variance_m2_for_givei(v)
      {:error, _} -> nil
    end
  end

  @doc "DO-229 UDRE variance in m² for a 4-bit UDREI value (`0..15`), or `nil` when unmonitored."
  @spec udre_variance_m2_for_udrei(0..255) :: float() | nil
  def udre_variance_m2_for_udrei(udrei) do
    case Numbers.integer(udrei, :u8) do
      {:ok, v} -> NIF.sbas_udre_variance_m2_for_udrei(v)
      {:error, _} -> nil
    end
  end

  def geo_nav(%__MODULE__{handle: handle}, geo_id), do: NIF.sbas_geo_nav(handle, geo_id)
  def geo_nav!(store, geo_id), do: bang(geo_nav(store, geo_id))

  @doc """
  The position and the clock of a GEO at `epoch` from its navigation message.

  `geo_nav` is the map of `geo_nav/2`, `epoch` seconds since J2000 or a civil time in GPS
  time, a `Sidereon.GNSS.Time.ExactEpoch` or an `ExactEpochQuery`. The position is
  extrapolated with the velocity and the acceleration of the message, however long ago it
  was sent. Returns `{:ok, %{position_ecef_m: {x, y, z}, clock_s: clock}}`. A `:ura_index`
  that is no integer from 0 to 255 gives `{:error, {:invalid_field, :ura_index}}`.
  """
  @spec geo_state(map(), epoch() | ExactEpoch.t() | ExactEpochQuery.t()) ::
          {:ok, %{position_ecef_m: {float(), float(), float()}, clock_s: float()}} | {:error, term()}
  def geo_state(%{position_ecef_m: _, t0_j2000_s: _} = geo_nav, epoch) do
    with {:ok, _index} <- message_field(Map.get(geo_nav, :ura_index), 0..255, :ura_index),
         {:ok, epoch} <- geo_state_epoch(epoch),
         {:ok, {position, clock_s}} <- NIF.sbas_geo_state(geo_nav, epoch),
         do: {:ok, %{position_ecef_m: position, clock_s: clock_s}}
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_geo_state)
  end

  def geo_state(_geo_nav, _epoch), do: {:error, :invalid_input}

  defp geo_state_epoch(%ExactEpoch{handle: handle}), do: {:ok, handle}
  defp geo_state_epoch(%ExactEpochQuery{handle: handle}), do: {:ok, handle}
  defp geo_state_epoch(epoch), do: epoch_seconds(epoch)

  @doc "Evaluate an SBAS-corrected broadcast satellite state."
  @option_keys [:mode]
  def corrected_position(
        %Broadcast{handle: broadcast},
        %__MODULE__{handle: store},
        geo_id,
        satellite_id,
        epoch,
        opts \\ []
      ) do
    with {:ok, t_j2000_s} <- epoch_seconds(epoch) do
      mode = mode_name(Keyword.get(opts, :mode, :mixed))

      case NIF.sbas_corrected_position(broadcast, store, geo_id, satellite_id, t_j2000_s, mode) do
        {:ok, {position, clock_s}} -> {:ok, %{position_ecef_m: position, clock_s: clock_s}}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sbas_corrected_position)
  end

  def corrected_position!(broadcast, store, geo_id, satellite_id, epoch, opts \\ []),
    do: bang(corrected_position(broadcast, store, geo_id, satellite_id, epoch, opts))

  @doc "Evaluate an SBAS-corrected state at exact state and broadcast-selection queries."
  @spec corrected_position_at_epoch_query(
          Broadcast.t(),
          t(),
          String.t(),
          String.t(),
          ExactEpochQuery.t(),
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  @option_keys [:mode, :selection_epoch_query]
  def corrected_position_at_epoch_query(broadcast, store, geo_id, satellite_id, epoch, opts \\ [])

  def corrected_position_at_epoch_query(
        %Broadcast{handle: broadcast},
        %__MODULE__{handle: store},
        geo_id,
        satellite_id,
        %ExactEpochQuery{handle: epoch},
        opts
      ) do
    selection_epoch =
      case Keyword.get(opts, :selection_epoch_query) do
        %ExactEpochQuery{handle: handle} -> handle
        nil -> epoch
        _ -> nil
      end

    if is_nil(selection_epoch) do
      {:error, :invalid_exact_epoch_query}
    else
      mode = mode_name(Keyword.get(opts, :mode, :mixed))

      case NIF.sbas_corrected_position_at_epoch_query(
             broadcast,
             store,
             geo_id,
             satellite_id,
             epoch,
             selection_epoch,
             mode
           ) do
        {:ok, {position, clock_s}} -> {:ok, %{position_ecef_m: position, clock_s: clock_s}}
        {:error, _} = error -> error
      end
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :sbas_corrected_position_at_epoch_query)
  end

  def corrected_position_at_epoch_query(_broadcast, _store, _geo, _satellite, _epoch, _opts),
    do: {:error, :invalid_exact_epoch_query}

  @doc "Read an SBAS-selected state using exact state and broadcast-selection queries."
  @spec selected_state_at_epoch_queries(
          Broadcast.t(),
          t(),
          String.t(),
          String.t(),
          ExactEpochQuery.t(),
          ExactEpochQuery.t(),
          keyword()
        ) :: {:ok, map() | nil} | {:error, term()}
  @option_keys [:mode]
  def selected_state_at_epoch_queries(broadcast, store, geo_id, satellite_id, state_query, selection_query, opts \\ []) do
    source_exact_epoch_hook(
      broadcast,
      store,
      geo_id,
      satellite_id,
      state_query,
      selection_query,
      "selected_state",
      nil,
      opts
    )
  end

  @doc "Read the SBAS transmission-placement clock at exact state and selection queries."
  @spec transmit_clock_at_epoch_queries(
          Broadcast.t(),
          t(),
          String.t(),
          String.t(),
          ExactEpochQuery.t(),
          ExactEpochQuery.t(),
          keyword()
        ) :: {:ok, %{clock_s: float(), degraded: atom() | nil} | nil} | {:error, term()}
  @option_keys [:mode]
  def transmit_clock_at_epoch_queries(broadcast, store, geo_id, satellite_id, state_query, selection_query, opts \\ []) do
    source_exact_epoch_hook(
      broadcast,
      store,
      geo_id,
      satellite_id,
      state_query,
      selection_query,
      "transmit_clock",
      nil,
      opts
    )
  end

  @doc "Evaluate SBAS-source clock relativity for a state at its exact query."
  @spec clock_relativity_for_state_at_epoch_query(
          Broadcast.t(),
          t(),
          String.t(),
          String.t(),
          ExactEpochQuery.t(),
          {number(), number(), number()},
          keyword()
        ) :: :not_applicable | :unavailable | {:term, float()} | {:error, term()}
  @option_keys [:mode]
  def clock_relativity_for_state_at_epoch_query(
        broadcast,
        store,
        geo_id,
        satellite_id,
        %ExactEpochQuery{} = state_query,
        position_ecef_m,
        opts \\ []
      ) do
    source_exact_epoch_hook(
      broadcast,
      store,
      geo_id,
      satellite_id,
      state_query,
      state_query,
      "clock_relativity",
      position_ecef_m,
      opts
    )
  end

  @doc "Read SBAS-source position variance at independent exact state and selection queries."
  @spec ephemeris_variance_at_epoch_queries(
          Broadcast.t(),
          t(),
          String.t(),
          String.t(),
          ExactEpochQuery.t(),
          ExactEpochQuery.t(),
          keyword()
        ) :: float() | nil | {:error, term()}
  @option_keys [:mode]
  def ephemeris_variance_at_epoch_queries(
        broadcast,
        store,
        geo_id,
        satellite_id,
        state_query,
        selection_query,
        opts \\ []
      ) do
    source_exact_epoch_hook(
      broadcast,
      store,
      geo_id,
      satellite_id,
      state_query,
      selection_query,
      "ephemeris_variance",
      nil,
      opts
    )
  end

  @doc "Return the time scale in which this SBAS-corrected ephemeris source is queried (`\"GPST\"`)."
  @spec query_time_scale(Broadcast.t(), t(), String.t(), keyword()) :: String.t() | nil | {:error, term()}
  @option_keys [:mode]
  def query_time_scale(%Broadcast{handle: broadcast}, %__MODULE__{handle: store}, geo_id, opts \\ [])
      when is_binary(geo_id) and is_list(opts) do
    NIF.sbas_query_time_scale(broadcast, store, geo_id, mode_name(Keyword.get(opts, :mode, :mixed)))
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :sbas_query_time_scale)
  end

  @doc """
  Evaluate SBAS-corrected ECEF position in metres and optional clock offset in
  seconds at `t_j2000_s` for the record selected at `selection_j2000_s`.
  """
  @spec try_position_optional_clock_selected_at_j2000_s(
          Broadcast.t(),
          t(),
          String.t(),
          String.t(),
          number(),
          number(),
          keyword()
        ) :: {:ok, EphemerisSource.optional_clock_state() | nil} | {:error, term()}
  def try_position_optional_clock_selected_at_j2000_s(
        %Broadcast{} = broadcast,
        %__MODULE__{} = store,
        geo_id,
        satellite_id,
        t_j2000_s,
        selection_j2000_s,
        opts \\ []
      )
      when is_binary(geo_id) and is_binary(satellite_id) and is_number(t_j2000_s) and is_number(selection_j2000_s) and
             is_list(opts) do
    broadcast
    |> CorrectedEphemeris.new(store, geo_id, opts)
    |> CorrectedEphemeris.try_position_optional_clock_selected_at_j2000_s(
      satellite_id,
      t_j2000_s,
      selection_j2000_s
    )
  end

  @doc """
  Evaluate SBAS-corrected ECEF velocity in metres per second at an exact
  transmission epoch query for the record selected at `selection_j2000_s`.
  """
  @spec velocity_selected_at_epoch_query(
          Broadcast.t(),
          t(),
          String.t(),
          String.t(),
          ExactEpochQuery.t(),
          number(),
          keyword()
        ) :: {:ok, {float(), float(), float()}} | {:error, term()}
  @option_keys [:mode]
  def velocity_selected_at_epoch_query(
        broadcast,
        store,
        geo_id,
        satellite_id,
        epoch_query,
        selection_j2000_s,
        opts \\ []
      )

  def velocity_selected_at_epoch_query(
        %Broadcast{handle: broadcast},
        %__MODULE__{handle: store},
        geo_id,
        satellite_id,
        %ExactEpochQuery{handle: epoch},
        selection_j2000_s,
        opts
      )
      when is_binary(geo_id) and is_binary(satellite_id) and is_number(selection_j2000_s) and is_list(opts) do
    NIF.sbas_velocity_selected_at_epoch_query(
      broadcast,
      store,
      geo_id,
      satellite_id,
      epoch,
      selection_j2000_s / 1.0,
      mode_name(Keyword.get(opts, :mode, :mixed))
    )
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :sbas_velocity_selected_at_epoch_query)
  end

  def velocity_selected_at_epoch_query(_broadcast, _store, _geo_id, _satellite_id, _epoch, _selection_j2000_s, _opts),
    do: {:error, :invalid_exact_epoch_query}

  defp source_exact_epoch_hook(
         %Broadcast{handle: broadcast},
         %__MODULE__{handle: store},
         geo_id,
         satellite_id,
         %ExactEpochQuery{handle: state_epoch},
         %ExactEpochQuery{handle: selection_epoch},
         hook,
         position_ecef_m,
         opts
       ) do
    NIF.sbas_source_exact_epoch_hook(
      broadcast,
      store,
      geo_id,
      satellite_id,
      state_epoch,
      selection_epoch,
      mode_name(Keyword.get(opts, :mode, :mixed)),
      hook,
      position_ecef_m
    )
    |> decode_source_hook()
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :sbas_source_exact_epoch_hook)
  end

  defp source_exact_epoch_hook(
         _broadcast,
         _store,
         _geo_id,
         _satellite_id,
         _state_query,
         _selection_query,
         _hook,
         _position,
         _opts
       ), do: {:error, :invalid_exact_epoch_query}

  defp decode_source_hook({:ok, nil}), do: {:ok, nil}

  defp decode_source_hook({:ok, {position_x, position_y, position_z, clock_s, group_delay_s, degraded}}) do
    {:ok,
     %{
       position_ecef_m: {position_x, position_y, position_z},
       clock_s: clock_s,
       group_delay_s: group_delay_s,
       degraded: degraded
     }}
  end

  defp decode_source_hook({:ok, {clock_s, degraded}}), do: {:ok, %{clock_s: clock_s, degraded: degraded}}

  defp decode_source_hook({:error, _} = error), do: error
  defp decode_source_hook(value) when is_number(value) or is_nil(value), do: value
  defp decode_source_hook(value), do: value

  @doc """
  Run SPP against an SBAS-corrected broadcast source.

  The call is `Sidereon.GNSS.Positioning.solve/4` over a
  `Sidereon.GNSS.SBAS.CorrectedEphemeris` and takes the options of that solve, plus
  `:mode` (`:mixed` by default) as in `Sidereon.GNSS.SBAS.CorrectedEphemeris`.

  The ionosphere is corrected unless `ionosphere: false` is stated. A grid of the GEO
  in the store that is usable at the epoch, neither expired nor withdrawn, gives it.
  Without such a grid each constellation takes the coefficients of the navigation
  product, as in every solve. `:sbas_iono_grid` states another grid, and coefficients or
  a Galileo model that you state replace the grid of the store.
  A satellite outside the grid is left out with the reason `:sbas_iono_uncovered`, so a
  solve can have fewer satellites with the grid, or too few. The field
  `ionosphere_models` of the solution's metadata says what each constellation took.
  `:sbas_iono_variance_model` (`:do229` or `:rtklib_age_scaled`) chooses the variance of
  the grid and is refused with `{:error, {:invalid_option, :sbas_iono_variance_model}}`
  where there is none.
  """
  @spec solve_broadcast(Broadcast.t(), t(), String.t(), [{String.t(), number()}], epoch(), keyword()) ::
          {:ok, Positioning.Solution.t()} | {:error, term()}
  def solve_broadcast(broadcast, store, geo_id, observations, epoch, opts \\ [])

  def solve_broadcast(%Broadcast{} = broadcast, %__MODULE__{} = store, geo_id, observations, epoch, opts)
      when is_binary(geo_id) and is_list(observations) do
    with {:ok, source, opts} <- solve_source(broadcast, store, geo_id, opts),
         do: Positioning.solve(source, observations, epoch, opts)
  end

  def solve_broadcast(_broadcast, _store, _geo_id, _observations, _epoch, _opts), do: {:error, :invalid_input}

  def solve_broadcast!(broadcast, store, geo_id, observations, epoch, opts \\ []),
    do: bang(solve_broadcast(broadcast, store, geo_id, observations, epoch, opts))

  @doc """
  The solve of `solve_broadcast/6` with an exact receive epoch, as
  `Sidereon.GNSS.Positioning.solve_at_exact_epoch/5`.
  """
  @spec solve_broadcast_at_exact_epoch(
          Broadcast.t(),
          t(),
          String.t(),
          [{String.t(), number()}],
          epoch(),
          ExactEpoch.t(),
          keyword()
        ) :: {:ok, Positioning.Solution.t()} | {:error, term()}
  def solve_broadcast_at_exact_epoch(broadcast, store, geo_id, observations, civil_epoch, exact_epoch, opts \\ [])

  def solve_broadcast_at_exact_epoch(
        %Broadcast{} = broadcast,
        %__MODULE__{} = store,
        geo_id,
        observations,
        civil_epoch,
        %ExactEpoch{} = exact_epoch,
        opts
      )
      when is_binary(geo_id) and is_list(observations) do
    with {:ok, source, opts} <- solve_source(broadcast, store, geo_id, opts),
         do: Positioning.solve_at_exact_epoch(source, observations, civil_epoch, exact_epoch, opts)
  end

  def solve_broadcast_at_exact_epoch(_broadcast, _store, _geo_id, _observations, _civil_epoch, _exact_epoch, _opts),
    do: {:error, :invalid_exact_epoch}

  # The corrected source with the `:mode` of the options, and the options of the solve,
  # whose names the solve checks.
  defp solve_source(broadcast, store, geo_id, opts) do
    if Keyword.keyword?(opts) do
      {mode, opts} = Keyword.pop(opts, :mode)

      with {:ok, mode} <- validate_mode_name(mode || :mixed),
           do: {:ok, %CorrectedEphemeris{broadcast: broadcast, store: store, geo_id: geo_id, mode: mode}, opts}
    else
      {:error, {:invalid_option, :opts}}
    end
  end

  defp validate_mode_name(:mixed), do: {:ok, "mixed"}
  defp validate_mode_name(:mixed_augmentation), do: {:ok, "mixed_augmentation"}
  defp validate_mode_name(:sbas_only), do: {:ok, "sbas_only"}
  defp validate_mode_name(value) when is_binary(value), do: {:ok, value}
  defp validate_mode_name(_other), do: {:error, {:invalid_option, :mode}}

  defp sbas_protection(fields) do
    %SbasProtection{
      hpl_m: fields.hpl_m,
      vpl_m: fields.vpl_m,
      d_major_m: fields.d_major_m,
      sigma_u_m: fields.sigma_u_m,
      d_east_m: fields.d_east_m,
      d_north_m: fields.d_north_m,
      d_en_m2: fields.d_en_m2
    }
  end

  defp max_staleness(opts) do
    case Keyword.fetch(opts, :max_staleness_s) do
      :error -> nil
      {:ok, seconds} -> seconds / 1.0
    end
  end

  defp build_store(nif, args, opts) do
    args = args ++ [max_staleness(opts), Keyword.get(opts, :allow_partial, false)]

    case apply(NIF, nif, args) do
      handle when is_reference(handle) -> {:ok, %__MODULE__{handle: handle}}
      {:error, _} = err -> err
      other -> {:error, other}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, nif)
  end

  defp block_struct(fields), do: struct!(LogBlock, Map.update!(fields, :message, &message_struct/1))
  defp message_struct(fields), do: struct!(Message, fields |> Map.update!(:kind, &kind_atom/1) |> decode_payload())

  defp decode_payload(%{payload: payload} = fields) when is_map(payload) do
    %{fields | payload: payload}
  end

  defp form_name(:framed_250), do: "framed_250"
  defp form_name(:body_226), do: "body_226"
  defp form_name(value) when is_binary(value), do: value

  defp mode_name(:mixed), do: "mixed"
  defp mode_name(:mixed_augmentation), do: "mixed_augmentation"
  defp mode_name(:sbas_only), do: "sbas_only"
  defp mode_name(value) when is_binary(value), do: value

  defp time_scale(:gpst), do: "GPST"
  defp time_scale(:gst), do: "GST"
  defp time_scale(:bdt), do: "BDT"
  defp time_scale(:utc), do: "UTC"
  defp time_scale(value) when is_binary(value), do: String.upcase(value)

  defp epoch_seconds(value) when is_number(value), do: {:ok, value / 1.0}
  defp epoch_seconds(value), do: Time.epoch_to_j2000_seconds_fractional(value)

  defp kind_atom("do_not_use"), do: :do_not_use
  defp kind_atom("prn_mask"), do: :prn_mask
  defp kind_atom("fast_corrections"), do: :fast_corrections
  defp kind_atom("integrity"), do: :integrity
  defp kind_atom("fast_degradation"), do: :fast_degradation
  defp kind_atom("geo_nav"), do: :geo_nav
  defp kind_atom("network_time"), do: :network_time
  defp kind_atom("geo_almanac"), do: :geo_almanac
  defp kind_atom("igp_mask"), do: :igp_mask
  defp kind_atom("mixed_corrections"), do: :mixed_corrections
  defp kind_atom("long_term_corrections"), do: :long_term_corrections
  defp kind_atom("iono_delays"), do: :iono_delays
  defp kind_atom("unsupported"), do: :unsupported
  defp kind_atom("valid"), do: :valid
  defp kind_atom("gap"), do: :gap
  defp kind_atom(other), do: other

  defp bang({:ok, value}), do: value
  defp bang({:error, reason}), do: raise(ArgumentError, inspect(reason))
end

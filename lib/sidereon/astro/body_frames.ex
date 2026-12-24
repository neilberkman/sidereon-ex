defmodule Sidereon.Astro.BodyFrames do
  @moduledoc """
  Body-fixed reference frames for the Sun, Moon, planets, and natural satellites.

  Provides frame-tagged Cartesian types distinct from Earth's ITRF/WGS84 types
  (`Sidereon.Frame.ItrfPositionM`, `Sidereon.Frame.Wgs84Geodetic`), IAU WGCCRE
  2015 rotational models (Archinal et al. 2018 and its 2019 correction, as
  tabulated in NAIF `pck00011.tpc`), NAIF binary PCK (`DAF/PCK`) readers for
  segment types 2, 3, and 20, lunar Principal-Axis (PA) and Mean-Earth (ME)
  frames for JPL DE421 (Williams et al. 2008) and DE440 (Park et al. 2021),
  spherical and triaxial ellipsoid geometry, planetocentric and planetographic
  coordinates, sub-observer points, illumination angles, and frame-tagged
  surface observers with light time, solar gravitational deflection, and
  special-relativistic stellar aberration.

  Every body-fixed position (`BodyFixedPositionKm`), state (`BodyFixedStateKm`),
  orientation (`BodyOrientation`), and surface observer (`BodySurfaceObserver`)
  carries its `BodyFixedFrame`. Mixing positions or states from different bodies
  or frame realizations returns a typed `%BodyFrameError{kind: :frame_mismatch}`.

  Functions accepting an epoch accept:

    * TDB seconds past J2000 as a float or integer;
    * a `%DateTime{}` with any UTC offset;
    * a `%NaiveDateTime{}` (interpreted as UTC);
    * an ISO 8601 / RFC 3339 string with optional numeric offset (parsed by the
      engine preserving its exact instant).
  """

  alias Sidereon.Astro.BodyFrames
  alias Sidereon.CoreDefaults
  alias Sidereon.Ephemeris
  alias Sidereon.NIF
  alias Sidereon.Validation.{NativeResult, Numbers, Options, Terms}

  @type vec3 :: {float(), float(), float()}
  @type mat3 :: [[float()]]
  @type mat6 :: [[float()]]
  @type maybe_non_finite :: number() | :nan | :infinity | :neg_infinity
  @type epoch :: maybe_non_finite() | DateTime.t() | NaiveDateTime.t() | String.t()
  @type moon_frame_series :: :de421 | :de440
  @type positive_longitude_sense :: :east | :west
  @type sub_point_method :: :near_point | :intercept

  # ── Typed errors ────────────────────────────────────────────────────────────

  defmodule BodyFrameError do
    @moduledoc """
    Typed error returned by body-fixed frame constructors, IAU orientation
    models, lunar frame conversions, and surface geometry routines.

    `kind` is one of `:invalid_input`, `:unknown_body`, `:frame_mismatch`,
    `:center_mismatch`, `:degenerate_geometry`, or `:non_finite`.
    """

    alias Sidereon.Astro.BodyFrames.BodyFixedFrame

    @enforce_keys [:kind, :detail, :message]
    defstruct [:kind, :detail, :message]

    @type kind ::
            :invalid_input
            | :unknown_body
            | :frame_mismatch
            | :center_mismatch
            | :degenerate_geometry
            | :non_finite

    @type t :: %__MODULE__{kind: kind(), detail: map(), message: String.t()}

    @doc false
    def from_nif(%{kind: :frame_mismatch, detail: %{expected: exp, actual: act} = detail, message: msg}) do
      %__MODULE__{
        kind: :frame_mismatch,
        detail: %{detail | expected: BodyFixedFrame.from_nif(exp), actual: BodyFixedFrame.from_nif(act)},
        message: msg
      }
    end

    def from_nif(%{kind: kind, detail: detail, message: msg}) do
      %__MODULE__{kind: kind, detail: detail, message: msg}
    end

    @doc false
    def invalid(field, reason) do
      %__MODULE__{
        kind: :invalid_input,
        detail: %{field: field, reason: reason},
        message: "invalid body-frame input #{field}: #{reason}"
      }
    end

    defimpl String.Chars do
      def to_string(%BodyFrameError{message: message}), do: message
    end
  end

  defmodule PckError do
    @moduledoc """
    Typed error returned while parsing or evaluating NAIF binary PCK (`DAF/PCK`)
    kernels and kernel pools.

    `kind` is one of `:io`, `:truncated`, `:unsupported_daf_id`,
    `:unsupported_binary_format`, `:unsupported_summary_shape`, `:invalid_field`,
    `:invalid_double_field`, `:unknown_frame`, `:out_of_coverage`,
    `:coverage_gap`, `:unsupported_segment_type`, `:invalid_segment_layout`,
    `:non_inertial_frame_rotation`, or `:non_finite`.
    """

    @enforce_keys [:kind, :detail, :message]
    defstruct [:kind, :detail, :message]

    @type kind ::
            :io
            | :truncated
            | :unsupported_daf_id
            | :unsupported_binary_format
            | :unsupported_summary_shape
            | :invalid_field
            | :invalid_double_field
            | :unknown_frame
            | :out_of_coverage
            | :coverage_gap
            | :unsupported_segment_type
            | :invalid_segment_layout
            | :non_inertial_frame_rotation
            | :non_finite

    @type t :: %__MODULE__{kind: kind(), detail: map(), message: String.t()}

    @doc false
    def from_nif(%{kind: kind, detail: detail, message: msg}) do
      %__MODULE__{kind: kind, detail: detail, message: msg}
    end

    @doc false
    def invalid_field(field, value) do
      %__MODULE__{
        kind: :invalid_field,
        detail: %{field: field, value: value},
        message: "invalid binary PCK/DAF field #{field}: #{inspect(value)}"
      }
    end

    defimpl String.Chars do
      def to_string(%PckError{message: message}), do: message
    end
  end

  defmodule BodyObserveError do
    @moduledoc """
    Typed error returned by `Sidereon.Astro.BodyFrames.observe_from_body_surface/4`.

    `kind` is one of `:body_frame` (carrying `%{cause: %BodyFrameError{}}`),
    `:spk` (carrying `%{cause: %{kind: atom(), detail: map(), message: String.t()}}`),
    `:observer_speed_exceeds_limit` (carrying `%{speed_km_s: float() | :infinity, limit_km_s: float()}`),
    `:non_finite`, `:degenerate_geometry`, or `:invalid_option`.
    """

    alias Sidereon.Astro.BodyFrames.BodyFrameError

    @enforce_keys [:kind, :detail, :message]
    defstruct [:kind, :detail, :message]

    @type kind ::
            :body_frame
            | :spk
            | :observer_speed_exceeds_limit
            | :non_finite
            | :degenerate_geometry
            | :invalid_option

    @type t :: %__MODULE__{kind: kind(), detail: map(), message: String.t()}

    @doc false
    def from_nif(%{kind: :body_frame, detail: %{cause: cause}, message: msg}) do
      %__MODULE__{
        kind: :body_frame,
        detail: %{cause: BodyFrameError.from_nif(cause)},
        message: msg
      }
    end

    def from_nif(%{kind: kind, detail: detail, message: msg}) do
      %__MODULE__{kind: kind, detail: detail, message: msg}
    end

    @doc false
    def invalid_option(option, reason) do
      %__MODULE__{
        kind: :invalid_option,
        detail: %{option: option, reason: reason},
        message: "invalid body-surface observe option #{inspect(option)}: #{inspect(reason)}"
      }
    end

    @doc false
    def body_frame(field, reason) do
      cause = BodyFrameError.invalid(field, reason)
      %__MODULE__{kind: :body_frame, detail: %{cause: cause}, message: "body-frame error: #{cause.message}"}
    end

    defimpl String.Chars do
      def to_string(%BodyObserveError{message: message}), do: message
    end
  end

  # ── Core tagged types ───────────────────────────────────────────────────────

  defmodule BodyFixedFrame do
    @moduledoc """
    Identifies a body-fixed reference frame by its realization kind and center body.

    Distinct from Earth's ITRF/WGS84 types. Two positions in different frames
    (even on the same body, such as `:moon_pa` vs `:moon_me` vs `:iau` Moon)
    cannot be mixed without explicit frame conversion.
    """

    alias Sidereon.Astro.BodyFrames.BodyFrameError
    alias Sidereon.Validation.{Numbers, Terms}

    @enforce_keys [:kind, :center_body_id]
    defstruct [:kind, :body, :series, :frame_id, :center_body_id]

    @type kind :: :iau | :moon_pa | :moon_me | :pck_frame
    @type t :: %__MODULE__{
            kind: kind(),
            body: atom() | nil,
            series: BodyFrames.moon_frame_series() | nil,
            frame_id: integer() | nil,
            center_body_id: integer()
          }

    @doc "Construct the `IAU_<BODY>` body-fixed frame for an IAU WGCCRE 2015 body atom."
    @spec iau(atom()) :: {:ok, t()} | {:error, BodyFrameError.t()}
    def iau(body) do
      case BodyFrames.iau_body_info(body) do
        {:ok, %{frame: frame}} -> {:ok, frame}
        {:error, _} = err -> err
      end
    end

    @doc "Construct the lunar Principal-Axis (PA) frame for `:de421` or `:de440`."
    @spec moon_pa(BodyFrames.moon_frame_series()) :: {:ok, t()} | {:error, BodyFrameError.t()}
    def moon_pa(series) do
      with {:ok, s} <-
             Terms.member(series, [:de421, :de440], fn _ ->
               BodyFrameError.invalid("series", "must be :de421 or :de440")
             end) do
        {:ok, %__MODULE__{kind: :moon_pa, series: s, center_body_id: BodyFrames.naif_moon_id()}}
      end
    end

    @doc "Construct the lunar Mean-Earth/Polar-Axis (ME) frame for `:de421` or `:de440`."
    @spec moon_me(BodyFrames.moon_frame_series()) :: {:ok, t()} | {:error, BodyFrameError.t()}
    def moon_me(series) do
      with {:ok, s} <-
             Terms.member(series, [:de421, :de440], fn _ ->
               BodyFrameError.invalid("series", "must be :de421 or :de440")
             end) do
        {:ok, %__MODULE__{kind: :moon_me, series: s, center_body_id: BodyFrames.naif_moon_id()}}
      end
    end

    @doc "Construct a binary PCK body-fixed frame tagged by NAIF `frame_id` and `body_id`."
    @spec pck_frame(integer(), integer()) :: {:ok, t()} | {:error, BodyFrameError.t()}
    def pck_frame(frame_id, body_id) do
      with {:ok, fid} <-
             Numbers.integer(frame_id, :i32,
               on_error: fn _ -> BodyFrameError.invalid("frame_id", "must be an i32 integer") end
             ),
           {:ok, bid} <-
             Numbers.integer(body_id, :i32,
               on_error: fn _ -> BodyFrameError.invalid("body_id", "must be an i32 integer") end
             ) do
        {:ok, %__MODULE__{kind: :pck_frame, frame_id: fid, center_body_id: bid}}
      end
    end

    @doc "NAIF integer identifier of the body at the center of `frame`."
    @spec center_body_id(t()) :: {:ok, integer()} | {:error, BodyFrameError.t()}
    def center_body_id(frame) do
      with {:ok, validated} <- validate(frame) do
        {:ok, validated.center_body_id}
      end
    end

    @doc false
    def from_nif(%{kind: kind, body: body, series: series, frame_id: fid, center_body_id: cid}) do
      %__MODULE__{kind: kind, body: body, series: series, frame_id: fid, center_body_id: cid}
    end

    @doc false
    def validate(%__MODULE__{kind: :iau, body: body, series: nil, frame_id: nil, center_body_id: cid})
        when is_atom(body) and not is_nil(body) and not is_boolean(body) do
      with {:ok, %{body: canonical_body, naif_id: expected_id, frame: canonical_frame}} <-
             BodyFrames.iau_body_info(body) do
        cond do
          body != canonical_body ->
            {:error, BodyFrameError.invalid("body", "must match canonical IAU body atom")}

          cid != expected_id ->
            {:error, BodyFrameError.invalid("center_body_id", "must match NAIF ID for IAU body")}

          true ->
            {:ok, canonical_frame}
        end
      end
    end

    def validate(%__MODULE__{kind: :moon_pa, body: nil, series: s, frame_id: nil, center_body_id: cid} = frame)
        when s in [:de421, :de440] do
      if cid == BodyFrames.naif_moon_id() do
        {:ok, frame}
      else
        {:error, BodyFrameError.invalid("center_body_id", "must equal NAIF Moon ID (301)")}
      end
    end

    def validate(%__MODULE__{kind: :moon_me, body: nil, series: s, frame_id: nil, center_body_id: cid} = frame)
        when s in [:de421, :de440] do
      if cid == BodyFrames.naif_moon_id() do
        {:ok, frame}
      else
        {:error, BodyFrameError.invalid("center_body_id", "must equal NAIF Moon ID (301)")}
      end
    end

    def validate(%__MODULE__{kind: :pck_frame, body: nil, series: nil, frame_id: fid, center_body_id: bid} = frame) do
      with {:ok, _fid} <-
             Numbers.integer(fid, :i32,
               on_error: fn _ -> BodyFrameError.invalid("frame_id", "must be an i32 integer") end
             ),
           {:ok, _bid} <-
             Numbers.integer(bid, :i32,
               on_error: fn _ -> BodyFrameError.invalid("body_id", "must be an i32 integer") end
             ) do
        {:ok, frame}
      end
    end

    def validate(_), do: {:error, BodyFrameError.invalid("frame", "expected valid %BodyFixedFrame{}")}

    @doc false
    def to_nif(frame) do
      with {:ok, validated} <- validate(frame) do
        case validated do
          %__MODULE__{kind: :iau, body: body} -> {:ok, {:iau, Atom.to_string(body)}}
          %__MODULE__{kind: :moon_pa, series: s} -> {:ok, {:moon_pa, s}}
          %__MODULE__{kind: :moon_me, series: s} -> {:ok, {:moon_me, s}}
          %__MODULE__{kind: :pck_frame, frame_id: fid, center_body_id: bid} -> {:ok, {:pck_frame, fid, bid}}
        end
      end
    end
  end

  defmodule BodyFixedPositionKm do
    @moduledoc "Cartesian `[x, y, z]` position in kilometres tagged with its `BodyFixedFrame`."

    alias BodyFrames.{BodyFixedFrame, BodyFrameError}

    @enforce_keys [:frame, :position_km]
    defstruct [:frame, :position_km]

    @type t :: %__MODULE__{frame: BodyFixedFrame.t(), position_km: BodyFrames.vec3()}

    @doc "Construct a validated body-fixed position in kilometres."
    @spec new(
            BodyFixedFrame.t(),
            {BodyFrames.maybe_non_finite(), BodyFrames.maybe_non_finite(), BodyFrames.maybe_non_finite()}
          ) ::
            {:ok, t()} | {:error, BodyFrameError.t()}
    def new(frame, position_km), do: BodyFrames.body_fixed_position_new(frame, position_km)

    @doc false
    def from_nif(%{frame: frame, position_km: pos}) do
      %__MODULE__{frame: BodyFixedFrame.from_nif(frame), position_km: pos}
    end
  end

  defmodule BodyFixedStateKm do
    @moduledoc "Cartesian position (km) and rotating-frame velocity (km/s) tagged with its `BodyFixedFrame`."

    alias BodyFrames.{BodyFixedFrame, BodyFrameError}

    @enforce_keys [:frame, :position_km, :velocity_km_s]
    defstruct [:frame, :position_km, :velocity_km_s]

    @type t :: %__MODULE__{
            frame: BodyFixedFrame.t(),
            position_km: BodyFrames.vec3(),
            velocity_km_s: BodyFrames.vec3()
          }

    @doc "Construct a validated body-fixed Cartesian state."
    @spec new(BodyFixedFrame.t(), tuple(), tuple()) :: {:ok, t()} | {:error, BodyFrameError.t()}
    def new(frame, position_km, velocity_km_s), do: BodyFrames.body_fixed_state_new(frame, position_km, velocity_km_s)

    @doc false
    def from_nif(%{frame: frame, position_km: pos, velocity_km_s: vel}) do
      %__MODULE__{frame: BodyFixedFrame.from_nif(frame), position_km: pos, velocity_km_s: vel}
    end
  end

  defmodule BodyInertialPositionKm do
    @moduledoc "Cartesian ICRF/J2000 position in kilometres centered on `center_body_id`."

    alias Sidereon.Astro.BodyFrames.BodyFrameError

    @enforce_keys [:center_body_id, :position_km]
    defstruct [:center_body_id, :position_km]

    @type t :: %__MODULE__{center_body_id: integer(), position_km: BodyFrames.vec3()}

    @doc "Construct a validated body-centered ICRF/J2000 position."
    @spec new(integer(), tuple()) :: {:ok, t()} | {:error, BodyFrameError.t()}
    def new(center_body_id, position_km), do: BodyFrames.body_inertial_position_new(center_body_id, position_km)

    @doc false
    def from_nif(%{center_body_id: cid, position_km: pos}) do
      %__MODULE__{center_body_id: cid, position_km: pos}
    end
  end

  defmodule BodyInertialStateKm do
    @moduledoc "Cartesian ICRF/J2000 position (km) and velocity (km/s) centered on `center_body_id`."

    alias Sidereon.Astro.BodyFrames.BodyFrameError

    @enforce_keys [:center_body_id, :position_km, :velocity_km_s]
    defstruct [:center_body_id, :position_km, :velocity_km_s]

    @type t :: %__MODULE__{
            center_body_id: integer(),
            position_km: BodyFrames.vec3(),
            velocity_km_s: BodyFrames.vec3()
          }

    @doc "Construct a validated body-centered ICRF/J2000 state."
    @spec new(integer(), tuple(), tuple()) :: {:ok, t()} | {:error, BodyFrameError.t()}
    def new(center_body_id, position_km, velocity_km_s),
      do: BodyFrames.body_inertial_state_new(center_body_id, position_km, velocity_km_s)

    @doc false
    def from_nif(%{center_body_id: cid, position_km: pos, velocity_km_s: vel}) do
      %__MODULE__{center_body_id: cid, position_km: pos, velocity_km_s: vel}
    end
  end

  defmodule BodyOrientation do
    @moduledoc """
    Instantaneous orientation of a `BodyFixedFrame` relative to ICRF/J2000 at a
    TDB epoch, carrying the 3x3 rotation matrix and its time derivative `dR/dt`.
    """

    alias BodyFrames.{
      BodyFixedFrame,
      BodyFixedPositionKm,
      BodyFixedStateKm,
      BodyFrameError,
      BodyInertialPositionKm,
      BodyInertialStateKm
    }

    @enforce_keys [:frame, :et_tdb_s, :rotation_icrf_to_fixed, :rotation_rate_icrf_to_fixed]
    defstruct [:frame, :et_tdb_s, :rotation_icrf_to_fixed, :rotation_rate_icrf_to_fixed]

    @type t :: %__MODULE__{
            frame: BodyFixedFrame.t(),
            et_tdb_s: float(),
            rotation_icrf_to_fixed: BodyFrames.mat3(),
            rotation_rate_icrf_to_fixed: BodyFrames.mat3()
          }

    @doc "Full 6x6 SPICE-layout state transformation matrix `[[R, 0], [dR/dt, R]]`."
    @spec state_transform_6x6(t()) :: {:ok, BodyFrames.mat6()} | {:error, BodyFrameError.t()}
    def state_transform_6x6(orientation), do: BodyFrames.state_transform_6x6(orientation)

    @doc "Angular velocity vector (rad/s) of `frame` relative to ICRF/J2000, expressed in ICRF/J2000."
    @spec angular_velocity_icrf_rad_s(t()) :: {:ok, BodyFrames.vec3()} | {:error, BodyFrameError.t()}
    def angular_velocity_icrf_rad_s(orientation), do: BodyFrames.angular_velocity_icrf_rad_s(orientation)

    @doc "Angular velocity vector (rad/s) of `frame` relative to ICRF/J2000, expressed in `frame`."
    @spec angular_velocity_fixed_rad_s(t()) :: {:ok, BodyFrames.vec3()} | {:error, BodyFrameError.t()}
    def angular_velocity_fixed_rad_s(orientation), do: BodyFrames.angular_velocity_fixed_rad_s(orientation)

    @doc "Transform a body-centered ICRF/J2000 position into `orientation.frame`."
    @spec icrf_to_body_fixed_position(t(), BodyInertialPositionKm.t()) ::
            {:ok, BodyFixedPositionKm.t()} | {:error, BodyFrameError.t()}
    def icrf_to_body_fixed_position(orientation, position),
      do: BodyFrames.icrf_to_body_fixed_position(orientation, position)

    @doc "Transform a body-fixed position in `orientation.frame` into body-centered ICRF/J2000."
    @spec body_fixed_to_icrf_position(t(), BodyFixedPositionKm.t()) ::
            {:ok, BodyInertialPositionKm.t()} | {:error, BodyFrameError.t()}
    def body_fixed_to_icrf_position(orientation, position),
      do: BodyFrames.body_fixed_to_icrf_position(orientation, position)

    @doc "Transform a body-centered ICRF/J2000 state into `orientation.frame`."
    @spec icrf_to_body_fixed_state(t(), BodyInertialStateKm.t()) ::
            {:ok, BodyFixedStateKm.t()} | {:error, BodyFrameError.t()}
    def icrf_to_body_fixed_state(orientation, state), do: BodyFrames.icrf_to_body_fixed_state(orientation, state)

    @doc "Transform a body-fixed state in `orientation.frame` into body-centered ICRF/J2000."
    @spec body_fixed_to_icrf_state(t(), BodyFixedStateKm.t()) ::
            {:ok, BodyInertialStateKm.t()} | {:error, BodyFrameError.t()}
    def body_fixed_to_icrf_state(orientation, state), do: BodyFrames.body_fixed_to_icrf_state(orientation, state)

    @doc false
    def from_nif(%{frame: frame, et_tdb_s: et, rotation_icrf_to_fixed: rot, rotation_rate_icrf_to_fixed: rate}) do
      %__MODULE__{
        frame: BodyFixedFrame.from_nif(frame),
        et_tdb_s: et,
        rotation_icrf_to_fixed: rot,
        rotation_rate_icrf_to_fixed: rate
      }
    end
  end

  defmodule IauOrientationAngles do
    @moduledoc """
    IAU WGCCRE 2015 north-pole right ascension, declination, prime-meridian
    angle (radians), and their time derivatives (rad/s) at a TDB epoch.
    """

    alias BodyFrames.{BodyFrameError, BodyOrientation}

    @enforce_keys [
      :body,
      :et_tdb_s,
      :pole_ra_rad,
      :pole_dec_rad,
      :prime_meridian_rad,
      :pole_ra_rate_rad_s,
      :pole_dec_rate_rad_s,
      :prime_meridian_rate_rad_s
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            body: atom(),
            et_tdb_s: float(),
            pole_ra_rad: float(),
            pole_dec_rad: float(),
            prime_meridian_rad: float(),
            pole_ra_rate_rad_s: float(),
            pole_dec_rate_rad_s: float(),
            prime_meridian_rate_rad_s: float()
          }

    @doc "Prime-meridian angle wrapped onto `[0, 2*pi)` radians."
    @spec prime_meridian_0_2pi_rad(t()) :: {:ok, float()} | {:error, BodyFrameError.t()}
    def prime_meridian_0_2pi_rad(angles), do: BodyFrames.iau_angles_prime_meridian_0_2pi_rad(angles)

    @doc "Pole right ascension wrapped onto `[0, 2*pi)` radians."
    @spec pole_ra_0_2pi_rad(t()) :: {:ok, float()} | {:error, BodyFrameError.t()}
    def pole_ra_0_2pi_rad(angles), do: BodyFrames.iau_angles_pole_ra_0_2pi_rad(angles)

    @doc "Build the `BodyOrientation` rotation matrix and rate from these angles."
    @spec to_orientation(t()) :: {:ok, BodyOrientation.t()} | {:error, BodyFrameError.t()}
    def to_orientation(angles), do: BodyFrames.iau_angles_to_orientation(angles)

    @doc false
    def from_nif(map), do: struct!(__MODULE__, map)
  end

  defmodule PckSegmentDescriptor do
    @moduledoc "Descriptor for one binary PCK segment from DAF summary records."

    @enforce_keys [
      :name,
      :start_et,
      :stop_et,
      :frame_id,
      :base_frame_id,
      :data_type,
      :start_address,
      :end_address
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            name: String.t(),
            start_et: float(),
            stop_et: float(),
            frame_id: integer(),
            base_frame_id: integer(),
            data_type: integer(),
            start_address: integer(),
            end_address: integer()
          }

    @doc false
    def from_nif(map), do: struct!(__MODULE__, map)
  end

  defmodule DafPck do
    @moduledoc "Parsed DAF/PCK directory containing the file record and segment descriptors."

    alias Sidereon.Astro.BodyFrames.PckSegmentDescriptor

    @enforce_keys [:file_record, :segments]
    defstruct [:file_record, :segments]

    @type t :: %__MODULE__{file_record: map(), segments: [PckSegmentDescriptor.t()]}

    @doc false
    def from_nif(%{file_record: fr, segments: segs}) do
      %__MODULE__{file_record: fr, segments: Enum.map(segs, &PckSegmentDescriptor.from_nif/1)}
    end
  end

  defmodule PckTransform do
    @moduledoc """
    Binary PCK transformation from a NAIF inertial `base_frame_id` into
    `frame_id` at `et_tdb_s`, carrying both rotation and rate `dR/dt`.
    """

    alias Sidereon.Astro.BodyFrames.BodyFrameError

    @enforce_keys [:frame_id, :base_frame_id, :et_tdb_s, :rotation, :rotation_rate]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            frame_id: integer(),
            base_frame_id: integer(),
            et_tdb_s: float(),
            rotation: BodyFrames.mat3(),
            rotation_rate: BodyFrames.mat3()
          }

    @doc "Full 6x6 SPICE-layout state transformation matrix `[[R, 0], [dR/dt, R]]`."
    @spec state_transform_6x6(t()) :: {:ok, BodyFrames.mat6()} | {:error, BodyFrameError.t()}
    def state_transform_6x6(transform), do: BodyFrames.pck_transform_state_transform_6x6(transform)

    @doc "Angular velocity vector (rad/s) of `frame_id` relative to `base_frame_id`, expressed in `base_frame_id`."
    @spec angular_velocity_base_rad_s(t()) :: {:ok, BodyFrames.vec3()} | {:error, BodyFrameError.t()}
    def angular_velocity_base_rad_s(transform), do: BodyFrames.pck_transform_angular_velocity_base_rad_s(transform)

    @doc false
    def from_nif(map), do: struct!(__MODULE__, map)
  end

  defmodule BinaryPck do
    @moduledoc """
    Loaded NAIF binary Planetary Constants Kernel (`DAF/PCK`, segment types 2,
    3, and 20, little- and big-endian).
    """

    alias BodyFrames.{BodyOrientation, PckError, PckSegmentDescriptor, PckTransform}
    alias Sidereon.NIF
    alias Sidereon.Validation.{Numbers, Terms}

    @enforce_keys [:handle]
    defstruct [:handle]

    @type t :: %__MODULE__{handle: reference()}

    @doc "Parse a binary PCK kernel from an in-memory binary."
    @spec from_bytes(binary()) :: {:ok, t()} | {:error, PckError.t()}
    def from_bytes(bytes) do
      with {:ok, bin} <- Terms.binary(bytes, fn _ -> PckError.invalid_field("bytes", "expected binary") end) do
        case NIF.body_frames_pck_from_bytes(bin) do
          {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
          {:error, err} -> {:error, PckError.from_nif(err)}
        end
      end
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("bytes", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    @doc "Load and parse a binary PCK kernel from a filesystem path."
    @spec load(String.t()) :: {:ok, t()} | {:error, PckError.t()}
    def load(path) do
      with {:ok, p} <- Terms.text(path, fn _ -> PckError.invalid_field("path", "expected valid UTF-8 path") end) do
        case NIF.body_frames_pck_load(p) do
          {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
          {:error, err} -> {:error, PckError.from_nif(err)}
        end
      end
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("path", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    @doc "Return parsed DAF file-record metadata."
    @spec file_record(t()) :: {:ok, map()} | {:error, PckError.t()}
    def file_record(%__MODULE__{handle: handle}) do
      {:ok, NIF.body_frames_pck_file_record(handle)}
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("pck", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def file_record(_), do: {:error, PckError.invalid_field("pck", "expected %BinaryPck{}")}

    @doc "Return parsed segment descriptors in DAF summary order."
    @spec segments(t()) :: {:ok, [PckSegmentDescriptor.t()]} | {:error, PckError.t()}
    def segments(%__MODULE__{handle: handle}) do
      case NIF.body_frames_pck_segments(handle) do
        {:ok, segs} -> {:ok, Enum.map(segs, &PckSegmentDescriptor.from_nif/1)}
        {:error, err} -> {:error, PckError.from_nif(err)}
      end
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("pck", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def segments(_), do: {:error, PckError.invalid_field("pck", "expected %BinaryPck{}")}

    @doc "Evaluate the highest-priority segment covering `epoch` for `frame_id` in its native base frame."
    @spec raw_transform(t(), integer(), BodyFrames.epoch()) :: {:ok, PckTransform.t()} | {:error, PckError.t()}
    def raw_transform(%__MODULE__{handle: handle}, frame_id, epoch) do
      with {:ok, fid} <-
             Numbers.integer(frame_id, :i32, on_error: fn _ -> PckError.invalid_field("frame_id", frame_id) end),
           {:ok, ep} <- BodyFrames.encode_pck_epoch(epoch) do
        case NIF.body_frames_pck_raw_transform(handle, fid, ep) do
          {:ok, map} -> {:ok, PckTransform.from_nif(map)}
          {:error, err} -> {:error, PckError.from_nif(err)}
        end
      end
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("pck", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def raw_transform(_, _, _), do: {:error, PckError.invalid_field("pck", "expected %BinaryPck{}")}

    @doc "Evaluate ICRF/J2000 to body-fixed `BodyOrientation` for `frame_id` and `center_body_id` at `epoch`."
    @spec orientation(t(), integer(), integer(), BodyFrames.epoch()) ::
            {:ok, BodyOrientation.t()} | {:error, PckError.t()}
    def orientation(%__MODULE__{handle: handle}, frame_id, center_body_id, epoch) do
      with {:ok, fid} <-
             Numbers.integer(frame_id, :i32, on_error: fn _ -> PckError.invalid_field("frame_id", frame_id) end),
           {:ok, cid} <-
             Numbers.integer(center_body_id, :i32,
               on_error: fn _ -> PckError.invalid_field("center_body_id", center_body_id) end
             ),
           {:ok, ep} <- BodyFrames.encode_pck_epoch(epoch) do
        case NIF.body_frames_pck_orientation(handle, fid, cid, ep) do
          {:ok, map} -> {:ok, BodyOrientation.from_nif(map)}
          {:error, err} -> {:error, PckError.from_nif(err)}
        end
      end
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("pck", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def orientation(_, _, _, _), do: {:error, PckError.invalid_field("pck", "expected %BinaryPck{}")}

    @doc "Evaluate the rotation and rate from NAIF inertial frame `inertial_frame_id` (`1..21`) to `frame_id`."
    @spec transform_from_inertial_frame(t(), integer(), integer(), BodyFrames.epoch()) ::
            {:ok, PckTransform.t()} | {:error, PckError.t()}
    def transform_from_inertial_frame(%__MODULE__{handle: handle}, frame_id, inertial_frame_id, epoch) do
      with {:ok, fid} <-
             Numbers.integer(frame_id, :i32, on_error: fn _ -> PckError.invalid_field("frame_id", frame_id) end),
           {:ok, ifid} <-
             Numbers.integer(inertial_frame_id, :i32,
               on_error: fn _ -> PckError.invalid_field("inertial_frame_id", inertial_frame_id) end
             ),
           {:ok, ep} <- BodyFrames.encode_pck_epoch(epoch) do
        case NIF.body_frames_pck_transform_from_inertial_frame(handle, fid, ifid, ep) do
          {:ok, map} -> {:ok, PckTransform.from_nif(map)}
          {:error, err} -> {:error, PckError.from_nif(err)}
        end
      end
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("pck", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def transform_from_inertial_frame(_, _, _, _), do: {:error, PckError.invalid_field("pck", "expected %BinaryPck{}")}
  end

  defmodule BinaryPckKernels do
    @moduledoc """
    Immutable binary PCK kernel pool queried with NAIF `PCKSFS` precedence:
    later-pushed kernels override earlier ones, and later segments within a
    kernel override earlier segments.
    """

    alias BodyFrames.{BinaryPck, BodyOrientation, PckError, PckTransform}
    alias Sidereon.NIF
    alias Sidereon.Validation.{Numbers, Terms}

    @enforce_keys [:handle]
    defstruct [:handle]

    @type t :: %__MODULE__{handle: reference()}

    @doc "Create an empty binary PCK kernel pool."
    @spec new() :: t()
    def new, do: %__MODULE__{handle: NIF.body_frames_pck_kernels_new()}

    @doc "Return a new pool with `pck` appended at highest precedence."
    @spec push(t(), BinaryPck.t()) :: {:ok, t()} | {:error, PckError.t()}
    def push(%__MODULE__{handle: h}, %BinaryPck{handle: p}) do
      {:ok, %__MODULE__{handle: NIF.body_frames_pck_kernels_push(h, p)}}
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("kernels", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def push(_, _), do: {:error, PckError.invalid_field("kernels", "expected %BinaryPckKernels{} and %BinaryPck{}")}

    @doc "Parse `bytes` and return a new pool with that kernel appended at highest precedence."
    @spec push_bytes(t(), binary()) :: {:ok, t()} | {:error, PckError.t()}
    def push_bytes(%__MODULE__{handle: h}, bytes) do
      with {:ok, bin} <- Terms.binary(bytes, fn _ -> PckError.invalid_field("bytes", "expected binary") end) do
        case NIF.body_frames_pck_kernels_push_bytes(h, bin) do
          {:ok, next} -> {:ok, %__MODULE__{handle: next}}
          {:error, err} -> {:error, PckError.from_nif(err)}
        end
      end
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("bytes", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def push_bytes(_, _), do: {:error, PckError.invalid_field("kernels", "expected %BinaryPckKernels{}")}

    @doc "Load a PCK file from `path` and return a new pool with it appended at highest precedence."
    @spec load(t(), String.t()) :: {:ok, t()} | {:error, PckError.t()}
    def load(%__MODULE__{handle: h}, path) do
      with {:ok, p} <- Terms.text(path, fn _ -> PckError.invalid_field("path", "expected valid UTF-8 path") end) do
        case NIF.body_frames_pck_kernels_load(h, p) do
          {:ok, next} -> {:ok, %__MODULE__{handle: next}}
          {:error, err} -> {:error, PckError.from_nif(err)}
        end
      end
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("path", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def load(_, _), do: {:error, PckError.invalid_field("kernels", "expected %BinaryPckKernels{}")}

    @doc "Number of kernels loaded in the pool."
    @spec len(t()) :: {:ok, non_neg_integer()} | {:error, PckError.t()}
    def len(%__MODULE__{handle: h}) do
      {:ok, NIF.body_frames_pck_kernels_len(h)}
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("kernels", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def len(_), do: {:error, PckError.invalid_field("kernels", "expected %BinaryPckKernels{}")}

    @doc "Whether the kernel pool is empty."
    @spec empty?(t()) :: {:ok, boolean()} | {:error, PckError.t()}
    def empty?(%__MODULE__{handle: h}) do
      {:ok, NIF.body_frames_pck_kernels_is_empty(h)}
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("kernels", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def empty?(_), do: {:error, PckError.invalid_field("kernels", "expected %BinaryPckKernels{}")}

    @doc "Return the loaded `%BinaryPck{}` handles in load order (lowest precedence first)."
    @spec kernels(t()) :: {:ok, [BinaryPck.t()]} | {:error, PckError.t()}
    def kernels(%__MODULE__{handle: h}) do
      {:ok, h |> NIF.body_frames_pck_kernels_list() |> Enum.map(&%BinaryPck{handle: &1})}
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("kernels", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def kernels(_), do: {:error, PckError.invalid_field("kernels", "expected %BinaryPckKernels{}")}

    @doc "Evaluate the highest-priority segment covering `epoch` for `frame_id` in its native base frame."
    @spec raw_transform(t(), integer(), BodyFrames.epoch()) :: {:ok, PckTransform.t()} | {:error, PckError.t()}
    def raw_transform(%__MODULE__{handle: h}, frame_id, epoch) do
      with {:ok, fid} <-
             Numbers.integer(frame_id, :i32, on_error: fn _ -> PckError.invalid_field("frame_id", frame_id) end),
           {:ok, ep} <- BodyFrames.encode_pck_epoch(epoch) do
        case NIF.body_frames_pck_kernels_raw_transform(h, fid, ep) do
          {:ok, map} -> {:ok, PckTransform.from_nif(map)}
          {:error, err} -> {:error, PckError.from_nif(err)}
        end
      end
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("kernels", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def raw_transform(_, _, _), do: {:error, PckError.invalid_field("kernels", "expected %BinaryPckKernels{}")}

    @doc "Evaluate ICRF/J2000 to body-fixed `BodyOrientation` for `frame_id` and `center_body_id` at `epoch`."
    @spec orientation(t(), integer(), integer(), BodyFrames.epoch()) ::
            {:ok, BodyOrientation.t()} | {:error, PckError.t()}
    def orientation(%__MODULE__{handle: h}, frame_id, center_body_id, epoch) do
      with {:ok, fid} <-
             Numbers.integer(frame_id, :i32, on_error: fn _ -> PckError.invalid_field("frame_id", frame_id) end),
           {:ok, cid} <-
             Numbers.integer(center_body_id, :i32,
               on_error: fn _ -> PckError.invalid_field("center_body_id", center_body_id) end
             ),
           {:ok, ep} <- BodyFrames.encode_pck_epoch(epoch) do
        case NIF.body_frames_pck_kernels_orientation(h, fid, cid, ep) do
          {:ok, map} -> {:ok, BodyOrientation.from_nif(map)}
          {:error, err} -> {:error, PckError.from_nif(err)}
        end
      end
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("kernels", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def orientation(_, _, _, _), do: {:error, PckError.invalid_field("kernels", "expected %BinaryPckKernels{}")}

    @doc "Evaluate the rotation and rate from NAIF inertial frame `inertial_frame_id` (`1..21`) to `frame_id`."
    @spec transform_from_inertial_frame(t(), integer(), integer(), BodyFrames.epoch()) ::
            {:ok, PckTransform.t()} | {:error, PckError.t()}
    def transform_from_inertial_frame(%__MODULE__{handle: h}, frame_id, inertial_frame_id, epoch) do
      with {:ok, fid} <-
             Numbers.integer(frame_id, :i32, on_error: fn _ -> PckError.invalid_field("frame_id", frame_id) end),
           {:ok, ifid} <-
             Numbers.integer(inertial_frame_id, :i32,
               on_error: fn _ -> PckError.invalid_field("inertial_frame_id", inertial_frame_id) end
             ),
           {:ok, ep} <- BodyFrames.encode_pck_epoch(epoch) do
        case NIF.body_frames_pck_kernels_transform_from_inertial_frame(h, fid, ifid, ep) do
          {:ok, map} -> {:ok, PckTransform.from_nif(map)}
          {:error, err} -> {:error, PckError.from_nif(err)}
        end
      end
    rescue
      e in ErlangError -> {:error, PckError.invalid_field("kernels", BodyFrames.native_error_reason(e, __STACKTRACE__))}
    end

    def transform_from_inertial_frame(_, _, _, _),
      do: {:error, PckError.invalid_field("kernels", "expected %BinaryPckKernels{}")}
  end

  defmodule BodyEllipsoid do
    @moduledoc "Reference sphere, oblate spheroid, or triaxial ellipsoid with semi-axes `(a_km, b_km, c_km)`."

    alias Sidereon.Astro.BodyFrames.BodyFrameError

    @enforce_keys [:a_km, :b_km, :c_km]
    defstruct [:a_km, :b_km, :c_km]

    @type t :: %__MODULE__{a_km: float(), b_km: float(), c_km: float()}

    @doc "Construct a triaxial ellipsoid with positive finite semi-axes in kilometres."
    @spec triaxial(BodyFrames.maybe_non_finite(), BodyFrames.maybe_non_finite(), BodyFrames.maybe_non_finite()) ::
            {:ok, t()} | {:error, BodyFrameError.t()}
    def triaxial(a_km, b_km, c_km), do: BodyFrames.ellipsoid_triaxial(a_km, b_km, c_km)

    @doc "Construct a spherical reference body (`a = b = c = radius_km`)."
    @spec sphere(BodyFrames.maybe_non_finite()) :: {:ok, t()} | {:error, BodyFrameError.t()}
    def sphere(radius_km), do: BodyFrames.ellipsoid_sphere(radius_km)

    @doc "Construct a biaxial ellipsoid (`a = b = equatorial_radius_km`, `c = polar_radius_km`)."
    @spec oblate(BodyFrames.maybe_non_finite(), BodyFrames.maybe_non_finite()) ::
            {:ok, t()} | {:error, BodyFrameError.t()}
    def oblate(equatorial_radius_km, polar_radius_km),
      do: BodyFrames.ellipsoid_oblate(equatorial_radius_km, polar_radius_km)

    @doc "Construct a biaxial ellipsoid from equatorial radius and polar flattening `f < 1`."
    @spec from_flattening(BodyFrames.maybe_non_finite(), BodyFrames.maybe_non_finite()) ::
            {:ok, t()} | {:error, BodyFrameError.t()}
    def from_flattening(equatorial_radius_km, flattening),
      do: BodyFrames.ellipsoid_from_flattening(equatorial_radius_km, flattening)

    @doc "Construct the `pck00011.tpc` reference ellipsoid for an IAU body atom."
    @spec from_iau_body(atom()) :: {:ok, t()} | {:error, BodyFrameError.t()}
    def from_iau_body(body), do: BodyFrames.ellipsoid_from_iau_body(body)

    @doc "Return `{a_km, b_km, c_km}`."
    @spec radii_km(t()) :: {:ok, BodyFrames.vec3()} | {:error, BodyFrameError.t()}
    def radii_km(%__MODULE__{a_km: a, b_km: b, c_km: c}) do
      with {:ok, %__MODULE__{a_km: af, b_km: bf, c_km: cf}} <- triaxial(a, b, c) do
        {:ok, {af, bf, cf}}
      end
    end

    def radii_km(_), do: {:error, BodyFrameError.invalid("ellipsoid", "expected %BodyEllipsoid{}")}

    @doc "Whether `a_km == b_km`."
    @spec biaxial?(t()) :: {:ok, boolean()} | {:error, BodyFrameError.t()}
    def biaxial?(ellipsoid), do: BodyFrames.ellipsoid_biaxial?(ellipsoid)

    @doc "Polar flattening `(a_km - c_km) / a_km`."
    @spec flattening(t()) :: {:ok, float()} | {:error, BodyFrameError.t()}
    def flattening(ellipsoid), do: BodyFrames.ellipsoid_flattening(ellipsoid)

    @doc "Outward unit surface normal at `surface_point_km` on the ellipsoid."
    @spec surface_normal(t(), tuple()) :: {:ok, BodyFrames.vec3()} | {:error, BodyFrameError.t()}
    def surface_normal(ellipsoid, surface_point_km),
      do: BodyFrames.ellipsoid_surface_normal(ellipsoid, surface_point_km)

    @doc "Nearest surface point and signed altitude (km) of `point_km`."
    @spec nearest_point(t(), tuple()) :: {:ok, {BodyFrames.vec3(), float()}} | {:error, BodyFrameError.t()}
    def nearest_point(ellipsoid, point_km), do: BodyFrames.ellipsoid_nearest_point(ellipsoid, point_km)

    @doc "Scale a non-zero body-fixed vector radially onto the ellipsoid surface."
    @spec surface_point_at_direction(t(), tuple()) :: {:ok, BodyFrames.vec3()} | {:error, BodyFrameError.t()}
    def surface_point_at_direction(ellipsoid, direction_km),
      do: BodyFrames.ellipsoid_surface_point_at_direction(ellipsoid, direction_km)

    @doc "First intersection of ray `(origin_km, direction_km)` with the ellipsoid surface (`nil` if it misses)."
    @spec surface_intercept(t(), tuple(), tuple()) :: {:ok, BodyFrames.vec3() | nil} | {:error, BodyFrameError.t()}
    def surface_intercept(ellipsoid, origin_km, direction_km),
      do: BodyFrames.ellipsoid_surface_intercept(ellipsoid, origin_km, direction_km)

    @doc false
    def from_nif(map), do: struct!(__MODULE__, map)
  end

  defmodule PlanetocentricPosition do
    @moduledoc "Planetocentric (latitudinal) coordinates: positive-east longitude, latitude (rad), and radius (km)."

    alias Sidereon.Astro.BodyFrames.BodyFrameError

    @enforce_keys [:longitude_east_rad, :latitude_rad, :radius_km]
    defstruct [:longitude_east_rad, :latitude_rad, :radius_km]

    @type t :: %__MODULE__{longitude_east_rad: float(), latitude_rad: float(), radius_km: float()}

    @doc "Construct validated planetocentric coordinates from radians and kilometres."
    @spec from_radians(BodyFrames.maybe_non_finite(), BodyFrames.maybe_non_finite(), BodyFrames.maybe_non_finite()) ::
            {:ok, t()} | {:error, BodyFrameError.t()}
    def from_radians(lon_rad, lat_rad, radius_km),
      do: BodyFrames.planetocentric_from_radians(lon_rad, lat_rad, radius_km)

    @doc "Construct validated planetocentric coordinates from degrees and kilometres."
    @spec from_degrees(BodyFrames.maybe_non_finite(), BodyFrames.maybe_non_finite(), BodyFrames.maybe_non_finite()) ::
            {:ok, t()} | {:error, BodyFrameError.t()}
    def from_degrees(lon_deg, lat_deg, radius_km),
      do: BodyFrames.planetocentric_from_degrees(lon_deg, lat_deg, radius_km)

    @doc "Positive-east longitude in degrees."
    @spec longitude_east_deg(t()) :: {:ok, float()} | {:error, BodyFrameError.t()}
    def longitude_east_deg(coords), do: BodyFrames.planetocentric_longitude_east_deg(coords)

    @doc "Planetocentric latitude in degrees."
    @spec latitude_deg(t()) :: {:ok, float()} | {:error, BodyFrameError.t()}
    def latitude_deg(coords), do: BodyFrames.planetocentric_latitude_deg(coords)

    @doc false
    def from_nif(map), do: struct!(__MODULE__, map)
  end

  defmodule PlanetographicPosition do
    @moduledoc """
    Planetographic coordinates with explicit `:east | :west` longitude sense,
    distinct from Earth's `Wgs84Geodetic`.
    """

    alias Sidereon.Astro.BodyFrames.BodyFrameError

    @enforce_keys [:longitude_rad, :latitude_rad, :altitude_km, :longitude_sense]
    defstruct [:longitude_rad, :latitude_rad, :altitude_km, :longitude_sense]

    @type t :: %__MODULE__{
            longitude_rad: float(),
            latitude_rad: float(),
            altitude_km: float(),
            longitude_sense: BodyFrames.positive_longitude_sense()
          }

    @doc "Construct validated planetographic coordinates from radians, kilometres, and longitude sense."
    @spec from_radians(
            BodyFrames.maybe_non_finite(),
            BodyFrames.maybe_non_finite(),
            BodyFrames.maybe_non_finite(),
            BodyFrames.positive_longitude_sense()
          ) :: {:ok, t()} | {:error, BodyFrameError.t()}
    def from_radians(lon_rad, lat_rad, altitude_km, sense),
      do: BodyFrames.planetographic_from_radians(lon_rad, lat_rad, altitude_km, sense)

    @doc "Construct validated planetographic coordinates from degrees, kilometres, and longitude sense."
    @spec from_degrees(
            BodyFrames.maybe_non_finite(),
            BodyFrames.maybe_non_finite(),
            BodyFrames.maybe_non_finite(),
            BodyFrames.positive_longitude_sense()
          ) :: {:ok, t()} | {:error, BodyFrameError.t()}
    def from_degrees(lon_deg, lat_deg, altitude_km, sense),
      do: BodyFrames.planetographic_from_degrees(lon_deg, lat_deg, altitude_km, sense)

    @doc "Planetographic longitude in degrees."
    @spec longitude_deg(t()) :: {:ok, float()} | {:error, BodyFrameError.t()}
    def longitude_deg(coords), do: BodyFrames.planetographic_longitude_deg(coords)

    @doc "Planetographic latitude in degrees."
    @spec latitude_deg(t()) :: {:ok, float()} | {:error, BodyFrameError.t()}
    def latitude_deg(coords), do: BodyFrames.planetographic_latitude_deg(coords)

    @doc false
    def from_nif(map), do: struct!(__MODULE__, map)
  end

  defmodule LocalEnuBasis do
    @moduledoc "Local East-North-Up orthonormal unit basis at a surface observer site."

    @enforce_keys [:east, :north, :up]
    defstruct [:east, :north, :up]

    @type t :: %__MODULE__{east: BodyFrames.vec3(), north: BodyFrames.vec3(), up: BodyFrames.vec3()}

    @doc false
    def from_nif(map), do: struct!(__MODULE__, map)
  end

  defmodule BodySurfaceLookAngle do
    @moduledoc "Topocentric look angle (clockwise azimuth from north, elevation, range, and ENU vector)."

    @enforce_keys [:azimuth_deg, :elevation_deg, :range_km, :azimuth_rad, :elevation_rad, :topocentric_enu_km]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            azimuth_deg: float(),
            elevation_deg: float(),
            range_km: float(),
            azimuth_rad: float(),
            elevation_rad: float(),
            topocentric_enu_km: BodyFrames.vec3()
          }

    @doc false
    def from_nif(map), do: struct!(__MODULE__, map)
  end

  defmodule BodySurfaceObserver do
    @moduledoc "Frame-tagged observer located on or above a solar-system body's reference ellipsoid."

    alias BodyFrames.{
      BodyEllipsoid,
      BodyFixedFrame,
      BodyFixedPositionKm,
      BodyFrameError,
      BodySurfaceLookAngle,
      LocalEnuBasis,
      PlanetocentricPosition,
      PlanetographicPosition
    }

    @enforce_keys [:frame, :ellipsoid, :position_km]
    defstruct [:frame, :ellipsoid, :position_km]

    @type t :: %__MODULE__{
            frame: BodyFixedFrame.t(),
            ellipsoid: BodyEllipsoid.t(),
            position_km: BodyFrames.vec3()
          }

    @doc "Construct a surface observer from a tagged `BodyFixedPositionKm` and `BodyEllipsoid`."
    @spec from_body_fixed(BodyFixedPositionKm.t(), BodyEllipsoid.t()) ::
            {:ok, t()} | {:error, BodyFrameError.t()}
    def from_body_fixed(position, ellipsoid), do: BodyFrames.observer_from_body_fixed(position, ellipsoid)

    @doc "Construct a surface observer from planetographic coordinates on `ellipsoid`."
    @spec from_planetographic(BodyFixedFrame.t(), BodyEllipsoid.t(), PlanetographicPosition.t()) ::
            {:ok, t()} | {:error, BodyFrameError.t()}
    def from_planetographic(frame, ellipsoid, coords),
      do: BodyFrames.observer_from_planetographic(frame, ellipsoid, coords)

    @doc "Construct a surface observer from planetocentric coordinates on `ellipsoid`."
    @spec from_planetocentric(BodyFixedFrame.t(), BodyEllipsoid.t(), PlanetocentricPosition.t()) ::
            {:ok, t()} | {:error, BodyFrameError.t()}
    def from_planetocentric(frame, ellipsoid, coords),
      do: BodyFrames.observer_from_planetocentric(frame, ellipsoid, coords)

    @doc "Return the observer's tagged `%BodyFixedPositionKm{}`."
    @spec position(t()) :: {:ok, BodyFixedPositionKm.t()} | {:error, BodyFrameError.t()}
    def position(%__MODULE__{frame: frame, ellipsoid: ellipsoid, position_km: pos}) do
      with {:ok, _} <- BodyEllipsoid.radii_km(ellipsoid),
           {:ok, %BodyFixedPositionKm{} = validated_pos} <- BodyFixedPositionKm.new(frame, pos) do
        {:ok, validated_pos}
      end
    end

    def position(_), do: {:error, BodyFrameError.invalid("observer", "expected %BodySurfaceObserver{}")}

    @doc "Outward unit surface normal at the observer's sub-observer point on `ellipsoid`."
    @spec surface_normal(t()) :: {:ok, BodyFrames.vec3()} | {:error, BodyFrameError.t()}
    def surface_normal(observer), do: BodyFrames.observer_surface_normal(observer)

    @doc "Local East-North-Up orthonormal basis at the observer's site."
    @spec local_enu_basis(t()) :: {:ok, LocalEnuBasis.t()} | {:error, BodyFrameError.t()}
    def local_enu_basis(observer), do: BodyFrames.observer_local_enu_basis(observer)

    @doc "Compute geometric topocentric look angle to a target in the same `BodyFixedFrame`."
    @spec look_angle_from_body_fixed(t(), BodyFixedPositionKm.t()) ::
            {:ok, BodySurfaceLookAngle.t()} | {:error, BodyFrameError.t()}
    def look_angle_from_body_fixed(observer, target), do: BodyFrames.observer_look_angle(observer, target)

    @doc false
    def from_nif(%{frame: frame, ellipsoid: ellipsoid, position_km: pos}) do
      %__MODULE__{
        frame: BodyFixedFrame.from_nif(frame),
        ellipsoid: BodyEllipsoid.from_nif(ellipsoid),
        position_km: pos
      }
    end
  end

  defmodule SubPointResult do
    @moduledoc "Result of a sub-observer point computation on a body's reference ellipsoid."

    alias Sidereon.Astro.BodyFrames.BodyFixedPositionKm

    @enforce_keys [:surface_point, :observer_to_surface_km, :range_km, :altitude_km, :surface_normal]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            surface_point: BodyFixedPositionKm.t(),
            observer_to_surface_km: BodyFrames.vec3(),
            range_km: float(),
            altitude_km: float(),
            surface_normal: BodyFrames.vec3()
          }

    @doc false
    def from_nif(%{surface_point: sp} = map) do
      struct!(__MODULE__, %{map | surface_point: BodyFixedPositionKm.from_nif(sp)})
    end
  end

  defmodule IlluminationAngles do
    @moduledoc "Surface phase, incidence, and emission angles in radians (with degree accessors)."

    alias Sidereon.Astro.BodyFrames.BodyFrameError

    @enforce_keys [:phase_rad, :incidence_rad, :emission_rad]
    defstruct @enforce_keys

    @type t :: %__MODULE__{phase_rad: float(), incidence_rad: float(), emission_rad: float()}

    @doc "Phase angle in degrees on `[0, 180]`."
    @spec phase_deg(t()) :: {:ok, float()} | {:error, BodyFrameError.t()}
    def phase_deg(angles), do: BodyFrames.illumination_phase_deg(angles)

    @doc "Incidence (solar zenith) angle in degrees on `[0, 180]`."
    @spec incidence_deg(t()) :: {:ok, float()} | {:error, BodyFrameError.t()}
    def incidence_deg(angles), do: BodyFrames.illumination_incidence_deg(angles)

    @doc "Emission angle in degrees on `[0, 180]`."
    @spec emission_deg(t()) :: {:ok, float()} | {:error, BodyFrameError.t()}
    def emission_deg(angles), do: BodyFrames.illumination_emission_deg(angles)

    @doc "Illuminator elevation above the local tangent plane in degrees (`90 - incidence_deg`)."
    @spec illuminator_elevation_deg(t()) :: {:ok, float()} | {:error, BodyFrameError.t()}
    def illuminator_elevation_deg(angles), do: BodyFrames.illumination_illuminator_elevation_deg(angles)

    @doc false
    def from_nif(map), do: struct!(__MODULE__, map)
  end

  defmodule BodyObserveOptions do
    @moduledoc "Options controlling light time, solar deflection, and stellar aberration in `observe_from_body_surface/4`."

    alias Sidereon.Astro.BodyFrames.BodyObserveError
    alias Sidereon.Validation.{Options, Terms}

    defstruct light_time: true, deflection: true, aberration: true

    @type t :: %__MODULE__{light_time: boolean(), deflection: boolean(), aberration: boolean()}

    @allowed [:light_time, :deflection, :aberration]

    @doc "Apparent observation options (`light_time: true, deflection: true, aberration: true`)."
    @spec default() :: t()
    def default, do: %__MODULE__{}

    @doc "Pure geometric options (`light_time: false, deflection: false, aberration: false`)."
    @spec geometric() :: t()
    def geometric, do: %__MODULE__{light_time: false, deflection: false, aberration: false}

    @doc "Astrometric options (`light_time: true, deflection: false, aberration: false`)."
    @spec astrometric() :: t()
    def astrometric, do: %__MODULE__{light_time: true, deflection: false, aberration: false}

    @doc "Build validated observation options from a keyword list."
    @spec new(keyword()) :: {:ok, t()} | {:error, BodyObserveError.t()}
    def new(opts \\ []) do
      with {:ok, kw} <-
             Options.validate(opts,
               allowed: @allowed,
               struct: __MODULE__,
               on_error: fn
                 {:unknown, key} -> BodyObserveError.invalid_option(key, :unknown_option)
                 {:wrong_struct, mod} -> BodyObserveError.invalid_option(:opts, {:wrong_struct, mod})
                 other -> BodyObserveError.invalid_option(:opts, other)
               end
             ) do
        case kw do
          %__MODULE__{light_time: lt, deflection: defl, aberration: ab} ->
            validate_flags(lt, defl, ab)

          list when is_list(list) ->
            validate_flags(
              CoreDefaults.option(list, :light_time, :body_observe, :light_time),
              CoreDefaults.option(list, :deflection, :body_observe, :deflection),
              CoreDefaults.option(list, :aberration, :body_observe, :aberration)
            )
        end
      end
    end

    defp validate_flags(lt, defl, ab) do
      with {:ok, lt} <- Terms.boolean(lt, fn _ -> BodyObserveError.invalid_option(:light_time, :not_boolean) end),
           {:ok, defl} <- Terms.boolean(defl, fn _ -> BodyObserveError.invalid_option(:deflection, :not_boolean) end),
           {:ok, ab} <- Terms.boolean(ab, fn _ -> BodyObserveError.invalid_option(:aberration, :not_boolean) end) do
        {:ok, %__MODULE__{light_time: lt, deflection: defl, aberration: ab}}
      end
    end
  end

  defmodule BodySurfaceObservation do
    @moduledoc "Topocentric observation result returned by `observe_from_body_surface/4`."

    alias Sidereon.Astro.BodyFrames.BodySurfaceLookAngle

    @enforce_keys [:look_angle, :light_time_s, :astrometric_icrf_km, :apparent_icrf_km, :apparent_body_fixed_km]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            look_angle: BodySurfaceLookAngle.t(),
            light_time_s: float(),
            astrometric_icrf_km: BodyFrames.vec3(),
            apparent_icrf_km: BodyFrames.vec3(),
            apparent_body_fixed_km: BodyFrames.vec3()
          }

    @doc false
    def from_nif(%{look_angle: la} = map) do
      struct!(__MODULE__, %{map | look_angle: BodySurfaceLookAngle.from_nif(la)})
    end
  end

  # ── Constants & IAU body catalog ────────────────────────────────────────────

  @doc "NAIF integer body identifier for the Moon (`301`)."
  @spec naif_moon_id() :: integer()
  def naif_moon_id, do: elem(NIF.body_frames_moon_constants(), 0)

  @doc "IAU 2015 / `pck00011.tpc` mean lunar radius in kilometres (`1737.4`)."
  @spec moon_mean_radius_km() :: float()
  def moon_mean_radius_km, do: elem(NIF.body_frames_moon_constants(), 1)

  @doc "NAIF binary PCK frame ID for `MOON_PA_DE421` (`31006`)."
  @spec moon_pa_de421_frame_id() :: integer()
  def moon_pa_de421_frame_id, do: elem(NIF.body_frames_moon_constants(), 2)

  @doc "NAIF fixed-offset frame ID for `MOON_ME_DE421` (`31007`)."
  @spec moon_me_de421_frame_id() :: integer()
  def moon_me_de421_frame_id, do: elem(NIF.body_frames_moon_constants(), 3)

  @doc "NAIF binary PCK frame ID for `MOON_PA_DE440` (`31008`)."
  @spec moon_pa_de440_frame_id() :: integer()
  def moon_pa_de440_frame_id, do: elem(NIF.body_frames_moon_constants(), 4)

  @doc "NAIF fixed-offset frame ID for `MOON_ME_DE440_ME421` (`31009`)."
  @spec moon_me_de440_me421_frame_id() :: integer()
  def moon_me_de440_me421_frame_id, do: elem(NIF.body_frames_moon_constants(), 5)

  @doc "All 61 IAU WGCCRE 2015 body atoms in ascending NAIF ID order."
  @spec iau_bodies() :: [atom()]
  def iau_bodies, do: NIF.body_frames_iau_bodies()

  @doc "Look up an IAU body atom by its NAIF integer body identifier."
  @spec iau_body_from_naif_id(integer()) :: {:ok, atom()} | {:error, BodyFrameError.t()}
  def iau_body_from_naif_id(naif_id) do
    with {:ok, id} <-
           Numbers.integer(naif_id, :i32,
             on_error: fn _ -> BodyFrameError.invalid("naif_id", "must be an i32 integer") end
           ) do
      decode_bf(NIF.body_frames_iau_body_from_naif_id(id), & &1)
    end
  end

  @doc """
  Metadata for an IAU WGCCRE 2015 body: NAIF ID, name, `IAU_<BODY>` frame name,
  reference triaxial semi-axes `radii_km`, retrograde rotation flag, tagged
  `BodyFixedFrame`, and standard planetographic `positive_longitude_sense`.
  """
  @spec iau_body_info(atom() | String.t()) :: {:ok, map()} | {:error, BodyFrameError.t()}
  def iau_body_info(body) do
    with {:ok, label} <- encode_body_label(body) do
      decode_bf(NIF.body_frames_iau_body_info(label), fn info ->
        %{info | frame: BodyFixedFrame.from_nif(info.frame)}
      end)
    end
  end

  @doc "Standard IAU/SPICE planetographic positive-longitude sense (`:east` or `:west`) for an IAU body."
  @spec positive_longitude_sense_for_iau_body(atom() | String.t()) ::
          {:ok, positive_longitude_sense()} | {:error, BodyFrameError.t()}
  def positive_longitude_sense_for_iau_body(body) do
    with {:ok, %{positive_longitude_sense: sense}} <- iau_body_info(body), do: {:ok, sense}
  end

  @doc "Sign factor mapping planetographic longitude to positive-east longitude (`+1.0` for `:east`, `-1.0` for `:west`)."
  @spec positive_longitude_sense_sign(positive_longitude_sense()) :: {:ok, float()} | {:error, BodyFrameError.t()}
  def positive_longitude_sense_sign(:east), do: {:ok, 1.0}
  def positive_longitude_sense_sign(:west), do: {:ok, -1.0}

  def positive_longitude_sense_sign(_),
    do: {:error, BodyFrameError.invalid("longitude_sense", "must be :east or :west")}

  # ── Frame-tagged value constructors & BodyOrientation transforms ────────────

  @doc false
  def body_fixed_position_new(frame, position_km) do
    with {:ok, frame_term} <- BodyFixedFrame.to_nif(frame),
         {:ok, pos_term} <- encode_vec3_or_non_finite(position_km, "position_km") do
      decode_bf(NIF.body_frames_fixed_position_new(frame_term, pos_term), &BodyFixedPositionKm.from_nif/1)
    end
  end

  @doc false
  def body_fixed_state_new(frame, position_km, velocity_km_s) do
    with {:ok, frame_term} <- BodyFixedFrame.to_nif(frame),
         {:ok, pos_term} <- encode_vec3_or_non_finite(position_km, "position_km"),
         {:ok, vel_term} <- encode_vec3_or_non_finite(velocity_km_s, "velocity_km_s") do
      decode_bf(NIF.body_frames_fixed_state_new(frame_term, pos_term, vel_term), &BodyFixedStateKm.from_nif/1)
    end
  end

  @doc false
  def body_inertial_position_new(center_body_id, position_km) do
    with {:ok, cid} <-
           Numbers.integer(center_body_id, :i32,
             on_error: fn _ -> BodyFrameError.invalid("center_body_id", "must be an i32 integer") end
           ),
         {:ok, pos_term} <- encode_vec3_or_non_finite(position_km, "position_km") do
      decode_bf(NIF.body_frames_inertial_position_new(cid, pos_term), &BodyInertialPositionKm.from_nif/1)
    end
  end

  @doc false
  def body_inertial_state_new(center_body_id, position_km, velocity_km_s) do
    with {:ok, cid} <-
           Numbers.integer(center_body_id, :i32,
             on_error: fn _ -> BodyFrameError.invalid("center_body_id", "must be an i32 integer") end
           ),
         {:ok, pos_term} <- encode_vec3_or_non_finite(position_km, "position_km"),
         {:ok, vel_term} <- encode_vec3_or_non_finite(velocity_km_s, "velocity_km_s") do
      decode_bf(NIF.body_frames_inertial_state_new(cid, pos_term, vel_term), &BodyInertialStateKm.from_nif/1)
    end
  end

  @doc "Full 6x6 state transformation matrix `[[R, 0], [dR/dt, R]]` for a `BodyOrientation`."
  @spec state_transform_6x6(BodyOrientation.t()) :: {:ok, mat6()} | {:error, BodyFrameError.t()}
  def state_transform_6x6(orientation) do
    with {:ok, {f, et, rot, rate}} <- encode_orientation(orientation) do
      decode_bf(NIF.body_frames_orientation_state_transform_6x6(f, et, rot, rate), & &1)
    end
  end

  @doc "Angular velocity vector (rad/s) of `orientation.frame` relative to ICRF/J2000, in ICRF/J2000."
  @spec angular_velocity_icrf_rad_s(BodyOrientation.t()) :: {:ok, vec3()} | {:error, BodyFrameError.t()}
  def angular_velocity_icrf_rad_s(orientation) do
    with {:ok, {f, et, rot, rate}} <- encode_orientation(orientation) do
      decode_bf(NIF.body_frames_orientation_angular_velocity_icrf(f, et, rot, rate), & &1)
    end
  end

  @doc "Angular velocity vector (rad/s) of `orientation.frame` relative to ICRF/J2000, in `orientation.frame`."
  @spec angular_velocity_fixed_rad_s(BodyOrientation.t()) :: {:ok, vec3()} | {:error, BodyFrameError.t()}
  def angular_velocity_fixed_rad_s(orientation) do
    with {:ok, {f, et, rot, rate}} <- encode_orientation(orientation) do
      decode_bf(NIF.body_frames_orientation_angular_velocity_fixed(f, et, rot, rate), & &1)
    end
  end

  @doc "Transform a body-centered ICRF/J2000 position into `orientation.frame`."
  @spec icrf_to_body_fixed_position(BodyOrientation.t(), BodyInertialPositionKm.t()) ::
          {:ok, BodyFixedPositionKm.t()} | {:error, BodyFrameError.t()}
  def icrf_to_body_fixed_position(orientation, %BodyInertialPositionKm{center_body_id: cid, position_km: pos}) do
    with {:ok, {f, et, rot, rate}} <- encode_orientation(orientation),
         {:ok, cid} <-
           Numbers.integer(cid, :i32,
             on_error: fn _ -> BodyFrameError.invalid("center_body_id", "must be an i32 integer") end
           ),
         {:ok, pos_term} <- encode_vec3_or_non_finite(pos, "position_km") do
      decode_bf(
        NIF.body_frames_icrf_to_body_fixed_position(f, et, rot, rate, cid, pos_term),
        &BodyFixedPositionKm.from_nif/1
      )
    end
  end

  def icrf_to_body_fixed_position(_, _),
    do: {:error, BodyFrameError.invalid("position", "expected %BodyOrientation{} and %BodyInertialPositionKm{}")}

  @doc "Transform a body-fixed position in `orientation.frame` into body-centered ICRF/J2000."
  @spec body_fixed_to_icrf_position(BodyOrientation.t(), BodyFixedPositionKm.t()) ::
          {:ok, BodyInertialPositionKm.t()} | {:error, BodyFrameError.t()}
  def body_fixed_to_icrf_position(orientation, %BodyFixedPositionKm{frame: pf, position_km: pos}) do
    with {:ok, {f, et, rot, rate}} <- encode_orientation(orientation),
         {:ok, pf_term} <- BodyFixedFrame.to_nif(pf),
         {:ok, pos_term} <- encode_vec3_or_non_finite(pos, "position_km") do
      decode_bf(
        NIF.body_frames_body_fixed_to_icrf_position(f, et, rot, rate, pf_term, pos_term),
        &BodyInertialPositionKm.from_nif/1
      )
    end
  end

  def body_fixed_to_icrf_position(_, _),
    do: {:error, BodyFrameError.invalid("position", "expected %BodyOrientation{} and %BodyFixedPositionKm{}")}

  @doc "Transform a body-centered ICRF/J2000 state into `orientation.frame`."
  @spec icrf_to_body_fixed_state(BodyOrientation.t(), BodyInertialStateKm.t()) ::
          {:ok, BodyFixedStateKm.t()} | {:error, BodyFrameError.t()}
  def icrf_to_body_fixed_state(orientation, %BodyInertialStateKm{
        center_body_id: cid,
        position_km: pos,
        velocity_km_s: vel
      }) do
    with {:ok, {f, et, rot, rate}} <- encode_orientation(orientation),
         {:ok, cid} <-
           Numbers.integer(cid, :i32,
             on_error: fn _ -> BodyFrameError.invalid("center_body_id", "must be an i32 integer") end
           ),
         {:ok, pos_term} <- encode_vec3_or_non_finite(pos, "position_km"),
         {:ok, vel_term} <- encode_vec3_or_non_finite(vel, "velocity_km_s") do
      decode_bf(
        NIF.body_frames_icrf_to_body_fixed_state(f, et, rot, rate, cid, pos_term, vel_term),
        &BodyFixedStateKm.from_nif/1
      )
    end
  end

  def icrf_to_body_fixed_state(_, _),
    do: {:error, BodyFrameError.invalid("state", "expected %BodyOrientation{} and %BodyInertialStateKm{}")}

  @doc "Transform a body-fixed state in `orientation.frame` into body-centered ICRF/J2000."
  @spec body_fixed_to_icrf_state(BodyOrientation.t(), BodyFixedStateKm.t()) ::
          {:ok, BodyInertialStateKm.t()} | {:error, BodyFrameError.t()}
  def body_fixed_to_icrf_state(orientation, %BodyFixedStateKm{frame: sf, position_km: pos, velocity_km_s: vel}) do
    with {:ok, {f, et, rot, rate}} <- encode_orientation(orientation),
         {:ok, sf_term} <- BodyFixedFrame.to_nif(sf),
         {:ok, pos_term} <- encode_vec3_or_non_finite(pos, "position_km"),
         {:ok, vel_term} <- encode_vec3_or_non_finite(vel, "velocity_km_s") do
      decode_bf(
        NIF.body_frames_body_fixed_to_icrf_state(f, et, rot, rate, sf_term, pos_term, vel_term),
        &BodyInertialStateKm.from_nif/1
      )
    end
  end

  def body_fixed_to_icrf_state(_, _),
    do: {:error, BodyFrameError.invalid("state", "expected %BodyOrientation{} and %BodyFixedStateKm{}")}

  # ── IAU WGCCRE 2015 models ──────────────────────────────────────────────────

  @doc "Evaluate IAU WGCCRE 2015 pole angles, prime meridian, and their rates for `body` at `epoch`."
  @spec iau_orientation_angles(atom() | String.t(), epoch()) ::
          {:ok, IauOrientationAngles.t()} | {:error, BodyFrameError.t()}
  def iau_orientation_angles(body, epoch) do
    with {:ok, label} <- encode_body_label(body),
         {:ok, ep} <- encode_bf_epoch(epoch) do
      decode_bf(NIF.body_frames_iau_orientation_angles(label, ep), &IauOrientationAngles.from_nif/1)
    end
  end

  @doc false
  def iau_angles_prime_meridian_0_2pi_rad(angles) do
    with {:ok, {label, et, ra, dec, w, dra, ddec, dw}} <- encode_iau_angles(angles) do
      decode_bf(NIF.body_frames_iau_angles_prime_meridian_0_2pi_rad(label, et, ra, dec, w, dra, ddec, dw), & &1)
    end
  end

  @doc false
  def iau_angles_pole_ra_0_2pi_rad(angles) do
    with {:ok, {label, et, ra, dec, w, dra, ddec, dw}} <- encode_iau_angles(angles) do
      decode_bf(NIF.body_frames_iau_angles_pole_ra_0_2pi_rad(label, et, ra, dec, w, dra, ddec, dw), & &1)
    end
  end

  @doc false
  def iau_angles_to_orientation(angles) do
    with {:ok, {label, et, ra, dec, w, dra, ddec, dw}} <- encode_iau_angles(angles) do
      decode_bf(
        NIF.body_frames_iau_angles_to_orientation(label, et, ra, dec, w, dra, ddec, dw),
        &BodyOrientation.from_nif/1
      )
    end
  end

  defp encode_iau_angles(%IauOrientationAngles{} = a) do
    with {:ok, label} <- encode_body_label(a.body),
         {:ok, et} <-
           Numbers.float_or_non_finite_atom(a.et_tdb_s,
             on_error: fn _ -> BodyFrameError.invalid("et_tdb_s", "must be a number") end
           ),
         {:ok, ra} <-
           Numbers.float_or_non_finite_atom(a.pole_ra_rad,
             on_error: fn _ -> BodyFrameError.invalid("pole_ra_rad", "must be a number") end
           ),
         {:ok, dec} <-
           Numbers.float_or_non_finite_atom(a.pole_dec_rad,
             on_error: fn _ -> BodyFrameError.invalid("pole_dec_rad", "must be a number") end
           ),
         {:ok, w} <-
           Numbers.float_or_non_finite_atom(a.prime_meridian_rad,
             on_error: fn _ -> BodyFrameError.invalid("prime_meridian_rad", "must be a number") end
           ),
         {:ok, dra} <-
           Numbers.float_or_non_finite_atom(a.pole_ra_rate_rad_s,
             on_error: fn _ -> BodyFrameError.invalid("pole_ra_rate_rad_s", "must be a number") end
           ),
         {:ok, ddec} <-
           Numbers.float_or_non_finite_atom(a.pole_dec_rate_rad_s,
             on_error: fn _ -> BodyFrameError.invalid("pole_dec_rate_rad_s", "must be a number") end
           ),
         {:ok, dw} <-
           Numbers.float_or_non_finite_atom(a.prime_meridian_rate_rad_s,
             on_error: fn _ -> BodyFrameError.invalid("prime_meridian_rate_rad_s", "must be a number") end
           ) do
      {:ok, {label, et, ra, dec, w, dra, ddec, dw}}
    end
  end

  defp encode_iau_angles(_), do: {:error, BodyFrameError.invalid("angles", "expected %IauOrientationAngles{}")}

  @doc "Evaluate ICRF-to-body-fixed `BodyOrientation` (rotation and rate) for `body` at `epoch`."
  @spec iau_orientation(atom() | String.t(), epoch()) :: {:ok, BodyOrientation.t()} | {:error, BodyFrameError.t()}
  def iau_orientation(body, epoch) do
    with {:ok, label} <- encode_body_label(body),
         {:ok, ep} <- encode_bf_epoch(epoch) do
      decode_bf(NIF.body_frames_iau_orientation(label, ep), &BodyOrientation.from_nif/1)
    end
  end

  @doc "Look up `naif_body_id` in the IAU WGCCRE 2015 catalog and evaluate its `BodyOrientation` at `epoch`."
  @spec iau_orientation_by_naif_id(integer(), epoch()) :: {:ok, BodyOrientation.t()} | {:error, BodyFrameError.t()}
  def iau_orientation_by_naif_id(naif_body_id, epoch) do
    with {:ok, id} <-
           Numbers.integer(naif_body_id, :i32,
             on_error: fn _ -> BodyFrameError.invalid("naif_body_id", "must be an i32 integer") end
           ),
         {:ok, ep} <- encode_bf_epoch(epoch) do
      decode_bf(NIF.body_frames_iau_orientation_by_naif_id(id, ep), &BodyOrientation.from_nif/1)
    end
  end

  # ── Binary PCK directory parser ─────────────────────────────────────────────

  @doc "Parse the DAF/PCK file record and segment directory from an in-memory binary."
  @spec parse_daf_pck(binary()) :: {:ok, DafPck.t()} | {:error, PckError.t()}
  def parse_daf_pck(bytes) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> PckError.invalid_field("bytes", "expected binary") end) do
      case NIF.body_frames_parse_daf_pck(bin) do
        {:ok, map} -> {:ok, DafPck.from_nif(map)}
        {:error, err} -> {:error, PckError.from_nif(err)}
      end
    end
  rescue
    e in ErlangError -> {:error, PckError.invalid_field("bytes", native_error_reason(e, __STACKTRACE__))}
  end

  @doc false
  def pck_transform_state_transform_6x6(transform) do
    with {:ok, {fid, bfid, et_t, rot_t, rate_t}} <- encode_pck_transform(transform) do
      decode_bf(NIF.body_frames_pck_transform_state_transform_6x6(fid, bfid, et_t, rot_t, rate_t), & &1)
    end
  end

  @doc false
  def pck_transform_angular_velocity_base_rad_s(transform) do
    with {:ok, {fid, bfid, et_t, rot_t, rate_t}} <- encode_pck_transform(transform) do
      decode_bf(NIF.body_frames_pck_transform_angular_velocity_base(fid, bfid, et_t, rot_t, rate_t), & &1)
    end
  end

  defp encode_pck_transform(%PckTransform{
         frame_id: fid,
         base_frame_id: bfid,
         et_tdb_s: et,
         rotation: rot,
         rotation_rate: rate
       }) do
    with {:ok, fid} <-
           Numbers.integer(fid, :i32,
             on_error: fn _ -> BodyFrameError.invalid("frame_id", "must be an i32 integer") end
           ),
         {:ok, bfid} <-
           Numbers.integer(bfid, :i32,
             on_error: fn _ -> BodyFrameError.invalid("base_frame_id", "must be an i32 integer") end
           ),
         {:ok, et_t} <-
           Numbers.float_or_non_finite_atom(et,
             on_error: fn _ -> BodyFrameError.invalid("et_tdb_s", "must be a number") end
           ),
         {:ok, rot_t} <- encode_mat3_or_non_finite(rot, "rotation"),
         {:ok, rate_t} <- encode_mat3_or_non_finite(rate, "rotation_rate") do
      {:ok, {fid, bfid, et_t, rot_t, rate_t}}
    end
  end

  defp encode_pck_transform(_), do: {:error, BodyFrameError.invalid("transform", "expected %PckTransform{}")}

  # ── Lunar PA / ME frames ────────────────────────────────────────────────────

  @doc "Metadata for lunar frame series `:de421` or `:de440` (frame IDs, Euler angles in arcseconds, tagged frames)."
  @spec moon_frame_series_info(moon_frame_series()) :: {:ok, map()} | {:error, BodyFrameError.t()}
  def moon_frame_series_info(series) do
    with {:ok, s} <- validate_moon_series_bf(series) do
      decode_bf(NIF.body_frames_moon_series_info(s), fn {pa_id, me_id, euler, pa_f, me_f} ->
        %{
          series: s,
          pa_frame_id: pa_id,
          me_frame_id: me_id,
          me_to_pa_euler_arcsec: euler,
          pa_frame: BodyFixedFrame.from_nif(pa_f),
          me_frame: BodyFixedFrame.from_nif(me_f)
        }
      end)
    end
  end

  @doc "Constant 3x3 rotation matrix from lunar Principal-Axis (PA) to Mean-Earth (ME) for `series`."
  @spec moon_pa_to_me_matrix(moon_frame_series()) :: {:ok, mat3()} | {:error, BodyFrameError.t()}
  def moon_pa_to_me_matrix(series) do
    with {:ok, s} <- validate_moon_series_bf(series) do
      decode_bf(NIF.body_frames_moon_pa_to_me_matrix(s), & &1)
    end
  end

  @doc "Constant 3x3 rotation matrix from lunar Mean-Earth (ME) to Principal-Axis (PA) for `series`."
  @spec moon_me_to_pa_matrix(moon_frame_series()) :: {:ok, mat3()} | {:error, BodyFrameError.t()}
  def moon_me_to_pa_matrix(series) do
    with {:ok, s} <- validate_moon_series_bf(series) do
      decode_bf(NIF.body_frames_moon_me_to_pa_matrix(s), & &1)
    end
  end

  @doc "Rotate a `MoonPa` position into the matching `MoonMe` frame."
  @spec moon_pa_to_me_position(BodyFixedPositionKm.t()) :: {:ok, BodyFixedPositionKm.t()} | {:error, BodyFrameError.t()}
  def moon_pa_to_me_position(%BodyFixedPositionKm{frame: frame, position_km: pos}) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, p} <- encode_vec3_or_non_finite(pos, "position_km") do
      decode_bf(NIF.body_frames_moon_pa_to_me_position(f, p), &BodyFixedPositionKm.from_nif/1)
    end
  end

  def moon_pa_to_me_position(_), do: {:error, BodyFrameError.invalid("position", "expected %BodyFixedPositionKm{}")}

  @doc "Rotate a `MoonMe` position into the matching `MoonPa` frame."
  @spec moon_me_to_pa_position(BodyFixedPositionKm.t()) :: {:ok, BodyFixedPositionKm.t()} | {:error, BodyFrameError.t()}
  def moon_me_to_pa_position(%BodyFixedPositionKm{frame: frame, position_km: pos}) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, p} <- encode_vec3_or_non_finite(pos, "position_km") do
      decode_bf(NIF.body_frames_moon_me_to_pa_position(f, p), &BodyFixedPositionKm.from_nif/1)
    end
  end

  def moon_me_to_pa_position(_), do: {:error, BodyFrameError.invalid("position", "expected %BodyFixedPositionKm{}")}

  @doc "Rotate a `MoonPa` state into the matching `MoonMe` frame."
  @spec moon_pa_to_me_state(BodyFixedStateKm.t()) :: {:ok, BodyFixedStateKm.t()} | {:error, BodyFrameError.t()}
  def moon_pa_to_me_state(%BodyFixedStateKm{frame: frame, position_km: pos, velocity_km_s: vel}) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, p} <- encode_vec3_or_non_finite(pos, "position_km"),
         {:ok, v} <- encode_vec3_or_non_finite(vel, "velocity_km_s") do
      decode_bf(NIF.body_frames_moon_pa_to_me_state(f, p, v), &BodyFixedStateKm.from_nif/1)
    end
  end

  def moon_pa_to_me_state(_), do: {:error, BodyFrameError.invalid("state", "expected %BodyFixedStateKm{}")}

  @doc "Rotate a `MoonMe` state into the matching `MoonPa` frame."
  @spec moon_me_to_pa_state(BodyFixedStateKm.t()) :: {:ok, BodyFixedStateKm.t()} | {:error, BodyFrameError.t()}
  def moon_me_to_pa_state(%BodyFixedStateKm{frame: frame, position_km: pos, velocity_km_s: vel}) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, p} <- encode_vec3_or_non_finite(pos, "position_km"),
         {:ok, v} <- encode_vec3_or_non_finite(vel, "velocity_km_s") do
      decode_bf(NIF.body_frames_moon_me_to_pa_state(f, p, v), &BodyFixedStateKm.from_nif/1)
    end
  end

  def moon_me_to_pa_state(_), do: {:error, BodyFrameError.invalid("state", "expected %BodyFixedStateKm{}")}

  @doc "Compose an ICRF-to-`MoonPa` `BodyOrientation` into ICRF-to-`MoonMe`."
  @spec moon_pa_to_me_orientation(BodyOrientation.t()) :: {:ok, BodyOrientation.t()} | {:error, BodyFrameError.t()}
  def moon_pa_to_me_orientation(orientation) do
    with {:ok, {f, et, rot, rate}} <- encode_orientation(orientation) do
      decode_bf(NIF.body_frames_moon_pa_to_me_orientation(f, et, rot, rate), &BodyOrientation.from_nif/1)
    end
  end

  @doc "Compose an ICRF-to-`MoonMe` `BodyOrientation` into ICRF-to-`MoonPa`."
  @spec moon_me_to_pa_orientation(BodyOrientation.t()) :: {:ok, BodyOrientation.t()} | {:error, BodyFrameError.t()}
  def moon_me_to_pa_orientation(orientation) do
    with {:ok, {f, et, rot, rate}} <- encode_orientation(orientation) do
      decode_bf(NIF.body_frames_moon_me_to_pa_orientation(f, et, rot, rate), &BodyOrientation.from_nif/1)
    end
  end

  @doc "Evaluate ICRF-to-`MoonPa(series)` `BodyOrientation` from a lunar binary PCK kernel."
  @spec moon_pa_orientation_from_pck(BinaryPck.t(), moon_frame_series(), epoch()) ::
          {:ok, BodyOrientation.t()} | {:error, PckError.t()}
  def moon_pa_orientation_from_pck(%BinaryPck{handle: h}, series, epoch) do
    with {:ok, s} <- validate_moon_series_pck(series),
         {:ok, ep} <- encode_pck_epoch(epoch) do
      decode_pck(NIF.body_frames_moon_pa_orientation_from_pck(h, s, ep), &BodyOrientation.from_nif/1)
    end
  rescue
    e in ErlangError -> {:error, PckError.invalid_field("pck", native_error_reason(e, __STACKTRACE__))}
  end

  def moon_pa_orientation_from_pck(_, _, _), do: {:error, PckError.invalid_field("pck", "expected %BinaryPck{}")}

  @doc "Evaluate ICRF-to-`MoonMe(series)` `BodyOrientation` from a lunar binary PCK kernel."
  @spec moon_me_orientation_from_pck(BinaryPck.t(), moon_frame_series(), epoch()) ::
          {:ok, BodyOrientation.t()} | {:error, PckError.t()}
  def moon_me_orientation_from_pck(%BinaryPck{handle: h}, series, epoch) do
    with {:ok, s} <- validate_moon_series_pck(series),
         {:ok, ep} <- encode_pck_epoch(epoch) do
      decode_pck(NIF.body_frames_moon_me_orientation_from_pck(h, s, ep), &BodyOrientation.from_nif/1)
    end
  rescue
    e in ErlangError -> {:error, PckError.invalid_field("pck", native_error_reason(e, __STACKTRACE__))}
  end

  def moon_me_orientation_from_pck(_, _, _), do: {:error, PckError.invalid_field("pck", "expected %BinaryPck{}")}

  @doc "Evaluate ICRF-to-`MoonPa(series)` `BodyOrientation` from a `BinaryPckKernels` pool."
  @spec moon_pa_orientation_from_kernels(BinaryPckKernels.t(), moon_frame_series(), epoch()) ::
          {:ok, BodyOrientation.t()} | {:error, PckError.t()}
  def moon_pa_orientation_from_kernels(%BinaryPckKernels{handle: h}, series, epoch) do
    with {:ok, s} <- validate_moon_series_pck(series),
         {:ok, ep} <- encode_pck_epoch(epoch) do
      decode_pck(NIF.body_frames_moon_pa_orientation_from_kernels(h, s, ep), &BodyOrientation.from_nif/1)
    end
  rescue
    e in ErlangError -> {:error, PckError.invalid_field("kernels", native_error_reason(e, __STACKTRACE__))}
  end

  def moon_pa_orientation_from_kernels(_, _, _),
    do: {:error, PckError.invalid_field("kernels", "expected %BinaryPckKernels{}")}

  @doc "Evaluate ICRF-to-`MoonMe(series)` `BodyOrientation` from a `BinaryPckKernels` pool."
  @spec moon_me_orientation_from_kernels(BinaryPckKernels.t(), moon_frame_series(), epoch()) ::
          {:ok, BodyOrientation.t()} | {:error, PckError.t()}
  def moon_me_orientation_from_kernels(%BinaryPckKernels{handle: h}, series, epoch) do
    with {:ok, s} <- validate_moon_series_pck(series),
         {:ok, ep} <- encode_pck_epoch(epoch) do
      decode_pck(NIF.body_frames_moon_me_orientation_from_kernels(h, s, ep), &BodyOrientation.from_nif/1)
    end
  rescue
    e in ErlangError -> {:error, PckError.invalid_field("kernels", native_error_reason(e, __STACKTRACE__))}
  end

  def moon_me_orientation_from_kernels(_, _, _),
    do: {:error, PckError.invalid_field("kernels", "expected %BinaryPckKernels{}")}

  # ── Ellipsoids, planetocentric, planetographic, sub-point, illumination ─────

  @doc false
  def ellipsoid_triaxial(a, b, c) do
    with {:ok, af} <-
           Numbers.float_or_non_finite_atom(a, on_error: fn _ -> BodyFrameError.invalid("a_km", "must be a number") end),
         {:ok, bf} <-
           Numbers.float_or_non_finite_atom(b, on_error: fn _ -> BodyFrameError.invalid("b_km", "must be a number") end),
         {:ok, cf} <-
           Numbers.float_or_non_finite_atom(c, on_error: fn _ -> BodyFrameError.invalid("c_km", "must be a number") end) do
      decode_bf(NIF.body_frames_ellipsoid_triaxial(af, bf, cf), &BodyEllipsoid.from_nif/1)
    end
  end

  @doc false
  def ellipsoid_sphere(r) do
    with {:ok, rf} <-
           Numbers.float_or_non_finite_atom(r,
             on_error: fn _ -> BodyFrameError.invalid("radius_km", "must be a number") end
           ) do
      decode_bf(NIF.body_frames_ellipsoid_sphere(rf), &BodyEllipsoid.from_nif/1)
    end
  end

  @doc false
  def ellipsoid_oblate(eq, polar) do
    with {:ok, eqf} <-
           Numbers.float_or_non_finite_atom(eq,
             on_error: fn _ -> BodyFrameError.invalid("equatorial_radius_km", "must be a number") end
           ),
         {:ok, pf} <-
           Numbers.float_or_non_finite_atom(polar,
             on_error: fn _ -> BodyFrameError.invalid("polar_radius_km", "must be a number") end
           ) do
      decode_bf(NIF.body_frames_ellipsoid_oblate(eqf, pf), &BodyEllipsoid.from_nif/1)
    end
  end

  @doc false
  def ellipsoid_from_flattening(eq, f) do
    with {:ok, eqf} <-
           Numbers.float_or_non_finite_atom(eq,
             on_error: fn _ -> BodyFrameError.invalid("equatorial_radius_km", "must be a number") end
           ),
         {:ok, ff} <-
           Numbers.float_or_non_finite_atom(f,
             on_error: fn _ -> BodyFrameError.invalid("flattening", "must be a number") end
           ) do
      decode_bf(NIF.body_frames_ellipsoid_from_flattening(eqf, ff), &BodyEllipsoid.from_nif/1)
    end
  end

  @doc false
  def ellipsoid_from_iau_body(body) do
    with {:ok, label} <- encode_body_label(body) do
      decode_bf(NIF.body_frames_ellipsoid_from_iau_body(label), &BodyEllipsoid.from_nif/1)
    end
  end

  @doc false
  def ellipsoid_biaxial?(ellipsoid) do
    with {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid) do
      decode_bf(NIF.body_frames_ellipsoid_is_biaxial(a, b, c), & &1)
    end
  end

  @doc false
  def ellipsoid_flattening(ellipsoid) do
    with {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid) do
      decode_bf(NIF.body_frames_ellipsoid_flattening(a, b, c), & &1)
    end
  end

  @doc false
  def ellipsoid_surface_normal(ellipsoid, pt) do
    with {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, pt_t} <- encode_vec3_or_non_finite(pt, "surface_point_km") do
      decode_bf(NIF.body_frames_ellipsoid_surface_normal(a, b, c, pt_t), & &1)
    end
  end

  @doc false
  def ellipsoid_nearest_point(ellipsoid, pt) do
    with {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, pt_t} <- encode_vec3_or_non_finite(pt, "point_km") do
      decode_bf(NIF.body_frames_ellipsoid_nearest_point(a, b, c, pt_t), & &1)
    end
  end

  @doc false
  def ellipsoid_surface_point_at_direction(ellipsoid, dir) do
    with {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, dir_t} <- encode_vec3_or_non_finite(dir, "direction_km") do
      decode_bf(NIF.body_frames_ellipsoid_surface_point_at_direction(a, b, c, dir_t), & &1)
    end
  end

  @doc false
  def ellipsoid_surface_intercept(ellipsoid, origin, dir) do
    with {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, orig_t} <- encode_vec3_or_non_finite(origin, "origin_km"),
         {:ok, dir_t} <- encode_vec3_or_non_finite(dir, "direction_km") do
      decode_bf(NIF.body_frames_ellipsoid_surface_intercept(a, b, c, orig_t, dir_t), & &1)
    end
  end

  @doc false
  def planetocentric_longitude_east_deg(coords) do
    with {:ok, {lon_t, lat_t, r_t}} <- encode_planetocentric(coords) do
      decode_bf(NIF.body_frames_planetocentric_longitude_east_deg(lon_t, lat_t, r_t), & &1)
    end
  end

  @doc false
  def planetocentric_latitude_deg(coords) do
    with {:ok, {lon_t, lat_t, r_t}} <- encode_planetocentric(coords) do
      decode_bf(NIF.body_frames_planetocentric_latitude_deg(lon_t, lat_t, r_t), & &1)
    end
  end

  @doc false
  def planetographic_longitude_deg(coords) do
    with {:ok, {lon_t, lat_t, alt_t, s}} <- encode_planetographic(coords) do
      decode_bf(NIF.body_frames_planetographic_longitude_deg(lon_t, lat_t, alt_t, s), & &1)
    end
  end

  @doc false
  def planetographic_latitude_deg(coords) do
    with {:ok, {lon_t, lat_t, alt_t, s}} <- encode_planetographic(coords) do
      decode_bf(NIF.body_frames_planetographic_latitude_deg(lon_t, lat_t, alt_t, s), & &1)
    end
  end

  defp encode_planetocentric(%PlanetocentricPosition{longitude_east_rad: lon, latitude_rad: lat, radius_km: r}) do
    with {:ok, lon_t} <-
           Numbers.float_or_non_finite_atom(lon,
             on_error: fn _ -> BodyFrameError.invalid("longitude_east_rad", "must be a number") end
           ),
         {:ok, lat_t} <-
           Numbers.float_or_non_finite_atom(lat,
             on_error: fn _ -> BodyFrameError.invalid("latitude_rad", "must be a number") end
           ),
         {:ok, r_t} <-
           Numbers.float_or_non_finite_atom(r,
             on_error: fn _ -> BodyFrameError.invalid("radius_km", "must be a number") end
           ) do
      {:ok, {lon_t, lat_t, r_t}}
    end
  end

  defp encode_planetocentric(_), do: {:error, BodyFrameError.invalid("coords", "expected %PlanetocentricPosition{}")}

  defp encode_planetographic(%PlanetographicPosition{
         longitude_rad: lon,
         latitude_rad: lat,
         altitude_km: alt,
         longitude_sense: sense
       }) do
    with {:ok, lon_t} <-
           Numbers.float_or_non_finite_atom(lon,
             on_error: fn _ -> BodyFrameError.invalid("longitude_rad", "must be a number") end
           ),
         {:ok, lat_t} <-
           Numbers.float_or_non_finite_atom(lat,
             on_error: fn _ -> BodyFrameError.invalid("latitude_rad", "must be a number") end
           ),
         {:ok, alt_t} <-
           Numbers.float_or_non_finite_atom(alt,
             on_error: fn _ -> BodyFrameError.invalid("altitude_km", "must be a number") end
           ),
         {:ok, s} <- validate_longitude_sense(sense) do
      {:ok, {lon_t, lat_t, alt_t, s}}
    end
  end

  defp encode_planetographic(_), do: {:error, BodyFrameError.invalid("coords", "expected %PlanetographicPosition{}")}

  @doc false
  def planetocentric_from_radians(lon, lat, r) do
    with {:ok, lon_t} <-
           Numbers.float_or_non_finite_atom(lon,
             on_error: fn _ -> BodyFrameError.invalid("longitude_east_rad", "must be a number") end
           ),
         {:ok, lat_t} <-
           Numbers.float_or_non_finite_atom(lat,
             on_error: fn _ -> BodyFrameError.invalid("latitude_rad", "must be a number") end
           ),
         {:ok, r_t} <-
           Numbers.float_or_non_finite_atom(r,
             on_error: fn _ -> BodyFrameError.invalid("radius_km", "must be a number") end
           ) do
      decode_bf(NIF.body_frames_planetocentric_from_radians(lon_t, lat_t, r_t), &PlanetocentricPosition.from_nif/1)
    end
  end

  @doc false
  def planetocentric_from_degrees(lon, lat, r) do
    with {:ok, lon_t} <-
           Numbers.float_or_non_finite_atom(lon,
             on_error: fn _ -> BodyFrameError.invalid("longitude_east_deg", "must be a number") end
           ),
         {:ok, lat_t} <-
           Numbers.float_or_non_finite_atom(lat,
             on_error: fn _ -> BodyFrameError.invalid("latitude_deg", "must be a number") end
           ),
         {:ok, r_t} <-
           Numbers.float_or_non_finite_atom(r,
             on_error: fn _ -> BodyFrameError.invalid("radius_km", "must be a number") end
           ) do
      decode_bf(NIF.body_frames_planetocentric_from_degrees(lon_t, lat_t, r_t), &PlanetocentricPosition.from_nif/1)
    end
  end

  @doc "Convert planetocentric coordinates to a frame-tagged body-fixed Cartesian position."
  @spec planetocentric_to_body_fixed(BodyFixedFrame.t(), PlanetocentricPosition.t()) ::
          {:ok, BodyFixedPositionKm.t()} | {:error, BodyFrameError.t()}
  def planetocentric_to_body_fixed(frame, %PlanetocentricPosition{
        longitude_east_rad: lon,
        latitude_rad: lat,
        radius_km: r
      }) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, lon_t} <-
           Numbers.float_or_non_finite_atom(lon,
             on_error: fn _ -> BodyFrameError.invalid("longitude_east_rad", "must be a number") end
           ),
         {:ok, lat_t} <-
           Numbers.float_or_non_finite_atom(lat,
             on_error: fn _ -> BodyFrameError.invalid("latitude_rad", "must be a number") end
           ),
         {:ok, r_t} <-
           Numbers.float_or_non_finite_atom(r,
             on_error: fn _ -> BodyFrameError.invalid("radius_km", "must be a number") end
           ) do
      decode_bf(NIF.body_frames_planetocentric_to_body_fixed(f, lon_t, lat_t, r_t), &BodyFixedPositionKm.from_nif/1)
    end
  end

  def planetocentric_to_body_fixed(_, _),
    do: {:error, BodyFrameError.invalid("coords", "expected %BodyFixedFrame{} and %PlanetocentricPosition{}")}

  @doc "Convert a frame-tagged body-fixed Cartesian position to planetocentric coordinates."
  @spec body_fixed_to_planetocentric(BodyFixedPositionKm.t()) ::
          {:ok, PlanetocentricPosition.t()} | {:error, BodyFrameError.t()}
  def body_fixed_to_planetocentric(%BodyFixedPositionKm{frame: frame, position_km: pos}) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, p} <- encode_vec3_or_non_finite(pos, "position_km") do
      decode_bf(NIF.body_frames_body_fixed_to_planetocentric(f, p), &PlanetocentricPosition.from_nif/1)
    end
  end

  def body_fixed_to_planetocentric(_),
    do: {:error, BodyFrameError.invalid("position", "expected %BodyFixedPositionKm{}")}

  @doc "Convert surface planetocentric `(longitude_east_rad, latitude_rad)` on `ellipsoid` to a body-fixed Cartesian position."
  @spec planetocentric_surface_to_body_fixed(
          BodyFixedFrame.t(),
          BodyEllipsoid.t(),
          maybe_non_finite(),
          maybe_non_finite()
        ) :: {:ok, BodyFixedPositionKm.t()} | {:error, BodyFrameError.t()}
  def planetocentric_surface_to_body_fixed(frame, ellipsoid, longitude_east_rad, latitude_rad) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, lon_t} <-
           Numbers.float_or_non_finite_atom(longitude_east_rad,
             on_error: fn _ -> BodyFrameError.invalid("longitude_east_rad", "must be a number") end
           ),
         {:ok, lat_t} <-
           Numbers.float_or_non_finite_atom(latitude_rad,
             on_error: fn _ -> BodyFrameError.invalid("latitude_rad", "must be a number") end
           ) do
      decode_bf(
        NIF.body_frames_planetocentric_surface_to_body_fixed(f, a, b, c, lon_t, lat_t),
        &BodyFixedPositionKm.from_nif/1
      )
    end
  end

  @doc false
  def planetographic_from_radians(lon, lat, alt, sense) do
    with {:ok, lon_t} <-
           Numbers.float_or_non_finite_atom(lon,
             on_error: fn _ -> BodyFrameError.invalid("longitude_rad", "must be a number") end
           ),
         {:ok, lat_t} <-
           Numbers.float_or_non_finite_atom(lat,
             on_error: fn _ -> BodyFrameError.invalid("latitude_rad", "must be a number") end
           ),
         {:ok, alt_t} <-
           Numbers.float_or_non_finite_atom(alt,
             on_error: fn _ -> BodyFrameError.invalid("altitude_km", "must be a number") end
           ),
         {:ok, s} <- validate_longitude_sense(sense) do
      decode_bf(NIF.body_frames_planetographic_from_radians(lon_t, lat_t, alt_t, s), &PlanetographicPosition.from_nif/1)
    end
  end

  @doc false
  def planetographic_from_degrees(lon, lat, alt, sense) do
    with {:ok, lon_t} <-
           Numbers.float_or_non_finite_atom(lon,
             on_error: fn _ -> BodyFrameError.invalid("longitude_deg", "must be a number") end
           ),
         {:ok, lat_t} <-
           Numbers.float_or_non_finite_atom(lat,
             on_error: fn _ -> BodyFrameError.invalid("latitude_deg", "must be a number") end
           ),
         {:ok, alt_t} <-
           Numbers.float_or_non_finite_atom(alt,
             on_error: fn _ -> BodyFrameError.invalid("altitude_km", "must be a number") end
           ),
         {:ok, s} <- validate_longitude_sense(sense) do
      decode_bf(NIF.body_frames_planetographic_from_degrees(lon_t, lat_t, alt_t, s), &PlanetographicPosition.from_nif/1)
    end
  end

  @doc "Convert planetographic coordinates on `ellipsoid` to a frame-tagged body-fixed Cartesian position."
  @spec planetographic_to_body_fixed(BodyFixedFrame.t(), BodyEllipsoid.t(), PlanetographicPosition.t()) ::
          {:ok, BodyFixedPositionKm.t()} | {:error, BodyFrameError.t()}
  def planetographic_to_body_fixed(frame, ellipsoid, %PlanetographicPosition{
        longitude_rad: lon,
        latitude_rad: lat,
        altitude_km: alt,
        longitude_sense: sense
      }) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, lon_t} <-
           Numbers.float_or_non_finite_atom(lon,
             on_error: fn _ -> BodyFrameError.invalid("longitude_rad", "must be a number") end
           ),
         {:ok, lat_t} <-
           Numbers.float_or_non_finite_atom(lat,
             on_error: fn _ -> BodyFrameError.invalid("latitude_rad", "must be a number") end
           ),
         {:ok, alt_t} <-
           Numbers.float_or_non_finite_atom(alt,
             on_error: fn _ -> BodyFrameError.invalid("altitude_km", "must be a number") end
           ),
         {:ok, s} <- validate_longitude_sense(sense) do
      decode_bf(
        NIF.body_frames_planetographic_to_body_fixed(f, a, b, c, lon_t, lat_t, alt_t, s),
        &BodyFixedPositionKm.from_nif/1
      )
    end
  end

  def planetographic_to_body_fixed(_, _, _),
    do:
      {:error,
       BodyFrameError.invalid("coords", "expected %BodyFixedFrame{}, %BodyEllipsoid{}, and %PlanetographicPosition{}")}

  @doc "Convert a frame-tagged body-fixed Cartesian position to planetographic coordinates."
  @spec body_fixed_to_planetographic(BodyFixedPositionKm.t(), BodyEllipsoid.t(), positive_longitude_sense()) ::
          {:ok, PlanetographicPosition.t()} | {:error, BodyFrameError.t()}
  def body_fixed_to_planetographic(%BodyFixedPositionKm{frame: frame, position_km: pos}, ellipsoid, longitude_sense) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, p} <- encode_vec3_or_non_finite(pos, "position_km"),
         {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, s} <- validate_longitude_sense(longitude_sense) do
      decode_bf(
        NIF.body_frames_body_fixed_to_planetographic(f, p, a, b, c, s),
        &PlanetographicPosition.from_nif/1
      )
    end
  end

  def body_fixed_to_planetographic(_, _, _),
    do:
      {:error,
       BodyFrameError.invalid("position", "expected %BodyFixedPositionKm{}, %BodyEllipsoid{}, and longitude sense")}

  @doc "Compute the geometric sub-observer point on `ellipsoid` using `:near_point` or `:intercept`."
  @spec sub_observer_point_on_body(BodyEllipsoid.t(), BodyFixedPositionKm.t(), sub_point_method()) ::
          {:ok, SubPointResult.t()} | {:error, BodyFrameError.t()}
  def sub_observer_point_on_body(ellipsoid, %BodyFixedPositionKm{frame: frame, position_km: pos}, method) do
    with {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, p} <- encode_vec3_or_non_finite(pos, "position_km"),
         {:ok, m} <-
           Terms.member(method, [:near_point, :intercept], fn _ ->
             BodyFrameError.invalid("method", "must be :near_point or :intercept")
           end) do
      decode_bf(NIF.body_frames_sub_observer_point(a, b, c, f, p, m), &SubPointResult.from_nif/1)
    end
  end

  def sub_observer_point_on_body(_, _, _),
    do:
      {:error,
       BodyFrameError.invalid(
         "observer_position",
         "expected %BodyEllipsoid{}, %BodyFixedPositionKm{}, and :near_point | :intercept"
       )}

  @doc "Compute geometric surface illumination angles (phase, incidence, emission) at `surface_point`."
  @spec surface_illumination_angles(
          BodyEllipsoid.t(),
          BodyFixedPositionKm.t(),
          BodyFixedPositionKm.t(),
          BodyFixedPositionKm.t()
        ) :: {:ok, IlluminationAngles.t()} | {:error, BodyFrameError.t()}
  def surface_illumination_angles(
        ellipsoid,
        %BodyFixedPositionKm{frame: sf, position_km: sp},
        %BodyFixedPositionKm{frame: of, position_km: op},
        %BodyFixedPositionKm{frame: ilf, position_km: ilp}
      ) do
    with {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, sf_t} <- BodyFixedFrame.to_nif(sf),
         {:ok, sp_t} <- encode_vec3_or_non_finite(sp, "surface_point"),
         {:ok, of_t} <- BodyFixedFrame.to_nif(of),
         {:ok, op_t} <- encode_vec3_or_non_finite(op, "observer_position"),
         {:ok, ilf_t} <- BodyFixedFrame.to_nif(ilf),
         {:ok, ilp_t} <- encode_vec3_or_non_finite(ilp, "illuminator_position") do
      decode_bf(
        NIF.body_frames_surface_illumination_angles(a, b, c, sf_t, sp_t, of_t, op_t, ilf_t, ilp_t),
        &IlluminationAngles.from_nif/1
      )
    end
  end

  def surface_illumination_angles(_, _, _, _),
    do:
      {:error,
       BodyFrameError.invalid("positions", "expected %BodyEllipsoid{} and three %BodyFixedPositionKm{} structs")}

  @doc false
  def illumination_phase_deg(angles) do
    with {:ok, {pt, it, et}} <- encode_illumination_angles(angles) do
      decode_bf(NIF.body_frames_illumination_phase_deg(pt, it, et), & &1)
    end
  end

  @doc false
  def illumination_incidence_deg(angles) do
    with {:ok, {pt, it, et}} <- encode_illumination_angles(angles) do
      decode_bf(NIF.body_frames_illumination_incidence_deg(pt, it, et), & &1)
    end
  end

  @doc false
  def illumination_emission_deg(angles) do
    with {:ok, {pt, it, et}} <- encode_illumination_angles(angles) do
      decode_bf(NIF.body_frames_illumination_emission_deg(pt, it, et), & &1)
    end
  end

  @doc false
  def illumination_illuminator_elevation_deg(angles) do
    with {:ok, {pt, it, et}} <- encode_illumination_angles(angles) do
      decode_bf(NIF.body_frames_illumination_illuminator_elevation_deg(pt, it, et), & &1)
    end
  end

  defp encode_illumination_angles(%IlluminationAngles{phase_rad: p, incidence_rad: i, emission_rad: e}) do
    with {:ok, pt} <-
           Numbers.float_or_non_finite_atom(p,
             on_error: fn _ -> BodyFrameError.invalid("phase_rad", "must be a number") end
           ),
         {:ok, it} <-
           Numbers.float_or_non_finite_atom(i,
             on_error: fn _ -> BodyFrameError.invalid("incidence_rad", "must be a number") end
           ),
         {:ok, et} <-
           Numbers.float_or_non_finite_atom(e,
             on_error: fn _ -> BodyFrameError.invalid("emission_rad", "must be a number") end
           ) do
      {:ok, {pt, it, et}}
    end
  end

  defp encode_illumination_angles(_), do: {:error, BodyFrameError.invalid("angles", "expected %IlluminationAngles{}")}

  # ── Surface observers & observe_from_body_surface ───────────────────────────

  @doc false
  def observer_from_body_fixed(%BodyFixedPositionKm{frame: frame, position_km: pos}, ellipsoid) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, p} <- encode_vec3_or_non_finite(pos, "position_km"),
         {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid) do
      decode_bf(NIF.body_frames_observer_from_body_fixed(f, p, a, b, c), &BodySurfaceObserver.from_nif/1)
    end
  end

  def observer_from_body_fixed(_, _),
    do: {:error, BodyFrameError.invalid("observer", "expected %BodyFixedPositionKm{} and %BodyEllipsoid{}")}

  @doc false
  def observer_from_planetographic(frame, ellipsoid, %PlanetographicPosition{
        longitude_rad: lon,
        latitude_rad: lat,
        altitude_km: alt,
        longitude_sense: sense
      }) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, lon_t} <-
           Numbers.float_or_non_finite_atom(lon,
             on_error: fn _ -> BodyFrameError.invalid("longitude_rad", "must be a number") end
           ),
         {:ok, lat_t} <-
           Numbers.float_or_non_finite_atom(lat,
             on_error: fn _ -> BodyFrameError.invalid("latitude_rad", "must be a number") end
           ),
         {:ok, alt_t} <-
           Numbers.float_or_non_finite_atom(alt,
             on_error: fn _ -> BodyFrameError.invalid("altitude_km", "must be a number") end
           ),
         {:ok, s} <- validate_longitude_sense(sense) do
      decode_bf(
        NIF.body_frames_observer_from_planetographic(f, a, b, c, lon_t, lat_t, alt_t, s),
        &BodySurfaceObserver.from_nif/1
      )
    end
  end

  def observer_from_planetographic(_, _, _),
    do:
      {:error,
       BodyFrameError.invalid("observer", "expected %BodyFixedFrame{}, %BodyEllipsoid{}, and %PlanetographicPosition{}")}

  @doc false
  def observer_from_planetocentric(frame, ellipsoid, %PlanetocentricPosition{
        longitude_east_rad: lon,
        latitude_rad: lat,
        radius_km: r
      }) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, lon_t} <-
           Numbers.float_or_non_finite_atom(lon,
             on_error: fn _ -> BodyFrameError.invalid("longitude_east_rad", "must be a number") end
           ),
         {:ok, lat_t} <-
           Numbers.float_or_non_finite_atom(lat,
             on_error: fn _ -> BodyFrameError.invalid("latitude_rad", "must be a number") end
           ),
         {:ok, r_t} <-
           Numbers.float_or_non_finite_atom(r,
             on_error: fn _ -> BodyFrameError.invalid("radius_km", "must be a number") end
           ) do
      decode_bf(
        NIF.body_frames_observer_from_planetocentric(f, a, b, c, lon_t, lat_t, r_t),
        &BodySurfaceObserver.from_nif/1
      )
    end
  end

  def observer_from_planetocentric(_, _, _),
    do:
      {:error,
       BodyFrameError.invalid("observer", "expected %BodyFixedFrame{}, %BodyEllipsoid{}, and %PlanetocentricPosition{}")}

  @doc false
  def observer_surface_normal(%BodySurfaceObserver{frame: frame, ellipsoid: ellipsoid, position_km: pos}) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, p} <- encode_vec3_or_non_finite(pos, "position_km") do
      decode_bf(NIF.body_frames_observer_surface_normal(f, a, b, c, p), & &1)
    end
  end

  def observer_surface_normal(_), do: {:error, BodyFrameError.invalid("observer", "expected %BodySurfaceObserver{}")}

  @doc false
  def observer_local_enu_basis(%BodySurfaceObserver{frame: frame, ellipsoid: ellipsoid, position_km: pos}) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, p} <- encode_vec3_or_non_finite(pos, "position_km") do
      decode_bf(NIF.body_frames_observer_local_enu_basis(f, a, b, c, p), &LocalEnuBasis.from_nif/1)
    end
  end

  def observer_local_enu_basis(_), do: {:error, BodyFrameError.invalid("observer", "expected %BodySurfaceObserver{}")}

  @doc false
  def observer_look_angle(
        %BodySurfaceObserver{frame: frame, ellipsoid: ellipsoid, position_km: pos},
        %BodyFixedPositionKm{frame: tf, position_km: tp}
      ) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, {a, b, c}} <- encode_ellipsoid(ellipsoid),
         {:ok, p} <- encode_vec3_or_non_finite(pos, "position_km"),
         {:ok, tf_t} <- BodyFixedFrame.to_nif(tf),
         {:ok, tp_t} <- encode_vec3_or_non_finite(tp, "target") do
      decode_bf(NIF.body_frames_observer_look_angle(f, a, b, c, p, tf_t, tp_t), &BodySurfaceLookAngle.from_nif/1)
    end
  end

  def observer_look_angle(_, _),
    do: {:error, BodyFrameError.invalid("target", "expected %BodySurfaceObserver{} and %BodyFixedPositionKm{}")}

  @doc """
  Observe `target` from a frame-tagged `BodySurfaceObserver` at `orientation.et_tdb_s`
  with optional light time, solar gravitational deflection, and special-relativistic
  stellar aberration.

  `target` is one of:

    * `{:spk, %Sidereon.Ephemeris{}, naif_id}`
    * `{:spk_kernels, [%Sidereon.Ephemeris{}, ...], naif_id}`
    * `{:barycentric_state, %Sidereon.Ephemeris{}, position_km, velocity_km_s}`
    * `{:direct_barycentric_states, %{observer_body_position_km: vec3, observer_body_velocity_km_s: vec3, target_position_km: vec3, target_velocity_km_s: vec3, sun_position_km: vec3 | nil}}`

  `opts` accepts a `%BodyObserveOptions{}` or keyword list with `:light_time`,
  `:deflection`, and `:aberration` (all defaulting to `true`).
  """
  @spec observe_from_body_surface(
          BodySurfaceObserver.t(),
          BodyOrientation.t(),
          tuple(),
          BodyObserveOptions.t() | keyword()
        ) :: {:ok, BodySurfaceObservation.t()} | {:error, BodyObserveError.t()}
  def observe_from_body_surface(observer, orientation, target, opts \\ [])

  def observe_from_body_surface(
        %BodySurfaceObserver{frame: obs_frame, ellipsoid: ellipsoid, position_km: obs_pos},
        %BodyOrientation{} = orientation,
        target,
        opts
      ) do
    with {:ok, %BodyObserveOptions{light_time: lt, deflection: defl, aberration: ab}} <- BodyObserveOptions.new(opts),
         {:ok, obs_f} <- wrap_bf(BodyFixedFrame.to_nif(obs_frame)),
         {:ok, {a, b, c}} <- wrap_bf(encode_ellipsoid(ellipsoid)),
         {:ok, obs_p} <- wrap_bf(encode_vec3_or_non_finite(obs_pos, "position_km")),
         {:ok, {ori_f, et, rot, rate}} <- wrap_bf(encode_orientation(orientation)),
         {:ok, target_term} <- encode_target(target) do
      case NIF.body_frames_observe_from_body_surface(
             obs_f,
             a,
             b,
             c,
             obs_p,
             ori_f,
             et,
             rot,
             rate,
             target_term,
             lt,
             defl,
             ab
           ) do
        {:ok, map} -> {:ok, BodySurfaceObservation.from_nif(map)}
        {:error, err} -> {:error, BodyObserveError.from_nif(err)}
      end
    end
  rescue
    e in ErlangError -> {:error, BodyObserveError.body_frame("observe", native_error_reason(e, __STACKTRACE__))}
  end

  def observe_from_body_surface(_, _, _, _),
    do: {:error, BodyObserveError.body_frame("observer", "expected %BodySurfaceObserver{} and %BodyOrientation{}")}

  # ── Internal encoding / decoding helpers ────────────────────────────────────

  @doc false
  def encode_pck_epoch(epoch) do
    case encode_bf_epoch(epoch) do
      {:ok, term} -> {:ok, term}
      {:error, %BodyFrameError{detail: detail}} -> {:error, PckError.invalid_field("epoch", detail)}
    end
  end

  defp encode_bf_epoch(%DateTime{} = dt) do
    with {:ok, tup} <- Terms.utc_datetime_nif_tuple(dt, fn _ -> BodyFrameError.invalid("epoch", "invalid DateTime") end) do
      {:ok, {:utc_tuple, tup}}
    end
  end

  defp encode_bf_epoch(%NaiveDateTime{} = dt) do
    with {:ok, tup} <-
           Terms.utc_datetime_nif_tuple(dt, fn _ -> BodyFrameError.invalid("epoch", "invalid NaiveDateTime") end) do
      {:ok, {:utc_tuple, tup}}
    end
  end

  defp encode_bf_epoch(text) when is_binary(text), do: {:ok, {:iso8601, text}}

  defp encode_bf_epoch(val) do
    with {:ok, f} <-
           Numbers.float_or_non_finite_atom(val,
             on_error: fn _ ->
               BodyFrameError.invalid("epoch", "expected et_tdb_s, DateTime, NaiveDateTime, or ISO 8601 string")
             end
           ) do
      {:ok, {:et_tdb_s, f}}
    end
  end

  defp encode_body_label(body) when is_atom(body) and not is_nil(body) and not is_boolean(body) do
    {:ok, Atom.to_string(body)}
  end

  defp encode_body_label(body) when is_binary(body) do
    if String.valid?(body) do
      {:ok, String.downcase(body)}
    else
      {:error, BodyFrameError.invalid("body", "expected valid UTF-8 IAU body name")}
    end
  end

  defp encode_body_label(_), do: {:error, BodyFrameError.invalid("body", "expected IAU body atom")}

  defp validate_moon_series_bf(series) do
    Terms.member(series, [:de421, :de440], fn _ -> BodyFrameError.invalid("series", "must be :de421 or :de440") end)
  end

  defp validate_moon_series_pck(series) do
    Terms.member(series, [:de421, :de440], fn _ -> PckError.invalid_field("series", series) end)
  end

  defp validate_longitude_sense(sense) do
    Terms.member(sense, [:east, :west], fn _ -> BodyFrameError.invalid("longitude_sense", "must be :east or :west") end)
  end

  defp encode_ellipsoid(%BodyEllipsoid{a_km: a, b_km: b, c_km: c}) do
    with {:ok, af} <-
           Numbers.float_or_non_finite_atom(a, on_error: fn _ -> BodyFrameError.invalid("a_km", "must be a number") end),
         {:ok, bf} <-
           Numbers.float_or_non_finite_atom(b, on_error: fn _ -> BodyFrameError.invalid("b_km", "must be a number") end),
         {:ok, cf} <-
           Numbers.float_or_non_finite_atom(c, on_error: fn _ -> BodyFrameError.invalid("c_km", "must be a number") end) do
      {:ok, {af, bf, cf}}
    end
  end

  defp encode_ellipsoid(_), do: {:error, BodyFrameError.invalid("ellipsoid", "expected %BodyEllipsoid{}")}

  defp encode_orientation(%BodyOrientation{
         frame: frame,
         et_tdb_s: et,
         rotation_icrf_to_fixed: rot,
         rotation_rate_icrf_to_fixed: rate
       }) do
    with {:ok, f} <- BodyFixedFrame.to_nif(frame),
         {:ok, et_t} <-
           Numbers.float_or_non_finite_atom(et,
             on_error: fn _ -> BodyFrameError.invalid("et_tdb_s", "must be a number") end
           ),
         {:ok, rot_t} <- encode_mat3_or_non_finite(rot, "rotation_icrf_to_fixed"),
         {:ok, rate_t} <- encode_mat3_or_non_finite(rate, "rotation_rate_icrf_to_fixed") do
      {:ok, {f, et_t, rot_t, rate_t}}
    end
  end

  defp encode_orientation(_), do: {:error, BodyFrameError.invalid("orientation", "expected %BodyOrientation{}")}

  defp encode_vec3_or_non_finite({x, y, z}, field) do
    on_err = fn _ -> BodyFrameError.invalid(field, "must be a 3-tuple of numbers") end

    with {:ok, xf} <- Numbers.float_or_non_finite_atom(x, on_error: on_err),
         {:ok, yf} <- Numbers.float_or_non_finite_atom(y, on_error: on_err),
         {:ok, zf} <- Numbers.float_or_non_finite_atom(z, on_error: on_err) do
      {:ok, {xf, yf, zf}}
    end
  end

  defp encode_vec3_or_non_finite(_, field), do: {:error, BodyFrameError.invalid(field, "must be a 3-tuple of numbers")}

  defp encode_mat3_or_non_finite([r0, r1, r2], field) do
    with {:ok, a} <- encode_row3(r0, field),
         {:ok, b} <- encode_row3(r1, field),
         {:ok, c} <- encode_row3(r2, field) do
      {:ok, [a, b, c]}
    end
  end

  defp encode_mat3_or_non_finite(_, field), do: {:error, BodyFrameError.invalid(field, "must be a 3x3 matrix")}

  defp encode_row3({a, b, c}, field), do: encode_row3([a, b, c], field)

  defp encode_row3([a, b, c], field) do
    on_err = fn _ -> BodyFrameError.invalid(field, "matrix cells must be numbers") end

    with {:ok, af} <- Numbers.float_or_non_finite_atom(a, on_error: on_err),
         {:ok, bf} <- Numbers.float_or_non_finite_atom(b, on_error: on_err),
         {:ok, cf} <- Numbers.float_or_non_finite_atom(c, on_error: on_err) do
      {:ok, [af, bf, cf]}
    end
  end

  defp encode_row3(_, field), do: {:error, BodyFrameError.invalid(field, "matrix rows must have 3 elements")}

  defp encode_target({:spk, %Ephemeris{handle: h}, naif_id}) do
    with {:ok, id} <-
           Numbers.integer(naif_id, :i32,
             on_error: fn _ -> BodyObserveError.body_frame("naif_id", "must be an i32 integer") end
           ) do
      {:ok, {:spk, h, id}}
    end
  end

  defp encode_target({:spk_kernels, kernels, naif_id}) do
    with {:ok, id} <-
           Numbers.integer(naif_id, :i32,
             on_error: fn _ -> BodyObserveError.body_frame("naif_id", "must be an i32 integer") end
           ),
         {:ok, kernel_list} <-
           Terms.list(kernels, fn _ ->
             BodyObserveError.body_frame("kernels", "expected list of %Sidereon.Ephemeris{}")
           end),
         {:ok, handles} <- extract_spk_handles(kernel_list) do
      {:ok, {:spk_kernels, handles, id}}
    end
  end

  defp encode_target({:barycentric_state, %Ephemeris{handle: h}, pos, vel}) do
    with {:ok, p} <- wrap_bf(encode_vec3_or_non_finite(pos, "position_km")),
         {:ok, v} <- wrap_bf(encode_vec3_or_non_finite(vel, "velocity_km_s")) do
      {:ok, {:barycentric_state, h, p, v}}
    end
  end

  @direct_target_keys [
    :observer_body_position_km,
    :observer_body_velocity_km_s,
    :target_position_km,
    :target_velocity_km_s,
    :sun_position_km
  ]

  defp encode_target({:direct_barycentric_states, %{} = spec}) when not is_struct(spec) do
    with {:ok, _} <-
           Options.validate(spec,
             allowed: @direct_target_keys,
             allow_map: true,
             on_error: fn
               {:unknown, key} -> BodyObserveError.invalid_option(key, :unknown_target_field)
               other -> BodyObserveError.body_frame("target", inspect(other))
             end
           ),
         {:ok, ob_p} <- fetch_vec3(spec, :observer_body_position_km),
         {:ok, ob_v} <- fetch_vec3(spec, :observer_body_velocity_km_s),
         {:ok, t_p} <- fetch_vec3(spec, :target_position_km),
         {:ok, t_v} <- fetch_vec3(spec, :target_velocity_km_s),
         {:ok, sun_p} <- fetch_optional_vec3(spec, :sun_position_km) do
      {:ok, {:direct_barycentric_states, ob_p, ob_v, t_p, t_v, sun_p}}
    end
  end

  defp encode_target(_), do: {:error, BodyObserveError.body_frame("target", "invalid BodyTarget specification")}

  defp extract_spk_handles(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn
      %Ephemeris{handle: h}, {:ok, acc} -> {:cont, {:ok, [h | acc]}}
      _, _ -> {:halt, {:error, BodyObserveError.body_frame("kernels", "expected list of %Sidereon.Ephemeris{}")}}
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  defp fetch_vec3(map, key) do
    case Map.fetch(map, key) do
      {:ok, val} -> wrap_bf(encode_vec3_or_non_finite(val, Atom.to_string(key)))
      :error -> {:error, BodyObserveError.body_frame(Atom.to_string(key), "missing required field")}
    end
  end

  defp fetch_optional_vec3(map, key) do
    case Map.get(map, key) do
      nil -> {:ok, nil}
      val -> wrap_bf(encode_vec3_or_non_finite(val, Atom.to_string(key)))
    end
  end

  defp wrap_bf({:ok, val}), do: {:ok, val}

  defp wrap_bf({:error, %BodyFrameError{} = cause}) do
    {:error,
     %BodyObserveError{kind: :body_frame, detail: %{cause: cause}, message: "body-frame error: #{cause.message}"}}
  end

  @doc false
  def native_error_reason(%ArgumentError{}, _stacktrace), do: "invalid handle or argument"
  def native_error_reason(%ErlangError{original: :nif_panicked}, _stacktrace), do: "native panic"
  def native_error_reason(%ErlangError{}, _stacktrace), do: "invalid native argument"
  def native_error_reason(exception, stacktrace), do: reraise(exception, stacktrace)

  defp decode_bf({:ok, val}, fun), do: NativeResult.map_value(val, fun)
  defp decode_bf({:error, %{} = err}, _fun), do: {:error, BodyFrameError.from_nif(err)}
  defp decode_bf({:error, reason}, _fun), do: {:error, BodyFrameError.invalid("native", inspect(reason))}

  defp decode_pck({:ok, val}, fun), do: NativeResult.map_value(val, fun)
  defp decode_pck({:error, %{} = err}, _fun), do: {:error, PckError.from_nif(err)}
  defp decode_pck({:error, reason}, _fun), do: {:error, PckError.invalid_field("native", reason)}
end

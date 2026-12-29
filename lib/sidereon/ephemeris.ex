defmodule Sidereon.Ephemeris do
  @moduledoc """
  JPL/NAIF SPK (DAF `.bsp`) ephemeris kernel reader.

  Computes positions and velocities of solar system bodies, spacecraft, and
  minor planets from JPL SPK/BSP kernels (DE421, DE440, Horizons exports, etc.).

  The kernel is parsed once into a loaded handle by `load/1`; querying never
  re-reads the file. Reading and evaluation are delegated to
  `sidereon_core::astro::spk`. It evaluates SPK segment types 1 (Modified
  Difference Arrays), 2 (Chebyshev position), 3 (Chebyshev state), 5 (discrete
  states with two-body propagation), 8 and 9 (Lagrange interpolation), 12 and 13
  (Hermite interpolation), 14 (Chebyshev polynomials with unequal intervals),
  15 (precessing conic), 17 (equinoctial elements), 18 (ESOC/DDID Hermite and
  Lagrange interpolation), 19 (ESOC/DDID piecewise interpolation), and 21
  (Extended Modified Difference Arrays) in both little-endian and big-endian
  DAF byte orders.

  ## Example

      {:ok, eph} = Sidereon.Ephemeris.load("de421.bsp")

      # Position and velocity at an ephemeris epoch (TDB seconds past J2000):
      {:ok, state} = Sidereon.Ephemeris.state(eph, :moon, :earth, 0.0)
      state.position_km
      state.velocity_km_s

      # Convenience: position only, from a DateTime or Julian Date (TDB):
      {:ok, {x, y, z}} = Sidereon.Ephemeris.position(eph, :sun, :earth, ~U[2024-01-01 12:00:00Z])

      # The parsed segment table:
      Sidereon.Ephemeris.segments(eph)

  ## Bodies

  Bodies may be given as atoms (`:ssb` / `:solar_system_barycenter`, `:mercury`,
  `:venus`, `:earth_moon_barycenter` / `:emb`, `:mars`, `:jupiter`, `:saturn`,
  `:uranus`, `:neptune`, `:pluto`, `:sun`, `:moon`, `:earth`) or as raw NAIF
  integer codes. Integer codes pass straight through to the reader, which is how
  spacecraft and minor-planet kernels are queried (e.g. `20000433` for 433 Eros).
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.Terms

  defstruct [:handle]

  @typedoc "A loaded SPK kernel handle."
  @type t :: %__MODULE__{handle: reference()}
  @type body :: atom() | integer()
  @type epoch :: DateTime.t() | NaiveDateTime.t() | float() | integer()
  @type vec3 :: {float(), float(), float()}

  @typedoc "One parsed SPK segment descriptor."
  @type segment :: %{
          name: String.t(),
          target: integer(),
          center: integer(),
          frame: integer(),
          data_type: integer(),
          start_et: float(),
          stop_et: float(),
          start_address: integer(),
          end_address: integer()
        }

  @typedoc "A body-to-center state from a kernel query."
  @type state :: %{
          target: integer(),
          center: integer(),
          position_km: vec3(),
          velocity_km_s: vec3(),
          frame: integer()
        }

  @typedoc "The record at the start of a kernel."
  @type file_record :: %{
          id_word: String.t(),
          file_type: String.t(),
          double_components: integer(),
          integer_components: integer(),
          internal_name: String.t(),
          forward_record: integer(),
          backward_record: integer(),
          free_address: integer(),
          byte_order: :little_endian | :big_endian,
          binary_format: String.t()
        }

  @type load_error :: {:file_error, File.posix()} | {:invalid_path, term()} | {:parse_error, term()}
  @type state_error ::
          {:invalid_body, term()}
          | {:unknown_body, integer()}
          | {:no_segment_path, integer(), integer()}
          | {:non_inertial_frame_rotation, integer(), integer()}
          | {:unsupported_segment_type, integer()}
          | {:missing_field, :frame}
          | {:invalid_option, atom()}
          | {:invalid_input, atom()}
          | {:nif_error, term()}
  @type position_error :: state_error() | {:invalid_datetime, term()}

  # Body atom -> NAIF integer code. Integer codes are accepted directly, so this
  # only needs the conventional names; the reader resolves the rest.
  @body_codes %{
    ssb: 0,
    solar_system_barycenter: 0,
    mercury: 1,
    mercury_barycenter: 1,
    venus: 2,
    venus_barycenter: 2,
    earth_moon_barycenter: 3,
    emb: 3,
    mars: 4,
    mars_barycenter: 4,
    jupiter: 5,
    jupiter_barycenter: 5,
    saturn: 6,
    saturn_barycenter: 6,
    uranus: 7,
    uranus_barycenter: 7,
    neptune: 8,
    neptune_barycenter: 8,
    pluto: 9,
    pluto_barycenter: 9,
    sun: 10,
    moon: 301,
    earth: 399
  }

  @doc """
  Load and parse an SPK/BSP ephemeris file into a handle.

  The file is read and parsed exactly once; the returned handle holds the parsed
  kernel and is passed to `state/4`, `segments/1`, and `position/4`. Returns
  `{:ok, ephemeris}` or `{:error, reason}` when the file cannot be read or parsed.

  ## Example

      {:ok, eph} = Sidereon.Ephemeris.load("/path/to/de421.bsp")
  """
  @spec load(term()) :: {:ok, t()} | {:error, load_error()}
  def load(path) when is_binary(path) do
    expanded = Path.expand(path)

    case File.read(expanded) do
      {:ok, bytes} -> load_bytes(bytes)
      {:error, reason} -> {:error, {:file_error, reason}}
    end
  end

  def load(path), do: {:error, {:invalid_path, path}}

  @doc """
  Parse an SPK/BSP ephemeris kernel from an in-memory byte buffer.

  Returns `{:ok, ephemeris}` or `{:error, {:parse_error, reason}}`.
  """
  @spec load_bytes(binary()) :: {:ok, t()} | {:error, {:parse_error, term()}}
  def load_bytes(bytes) when is_binary(bytes) do
    case NIF.spk_load(bytes) do
      handle when is_reference(handle) -> {:ok, %__MODULE__{handle: handle}}
      {:error, reason} -> {:error, {:parse_error, reason}}
      other -> {:error, {:parse_error, other}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :spk_load, :parse_error)
  end

  @doc """
  Like `load/1` but raises on failure.
  """
  @spec load!(String.t()) :: t()
  def load!(path) when is_binary(path) do
    case load(path) do
      {:ok, ephemeris} ->
        ephemeris

      {:error, reason} ->
        raise ArgumentError, "could not load SPK/BSP #{path}: #{inspect(reason)}"
    end
  end

  @doc """
  The kernel's parsed segment descriptors, in DAF summary order.

  Each entry is a map with `:name`, `:target`, `:center`, `:frame`,
  `:data_type`, `:start_et`, `:stop_et`, `:start_address`, and `:end_address`.
  Coverage epochs (`:start_et` / `:stop_et`) are ephemeris (TDB) seconds past
  J2000.
  """
  @spec segments(t()) :: [segment()]
  def segments(%__MODULE__{handle: handle}), do: NIF.spk_segments(handle)

  @doc """
  The DAF internal file name recorded in the kernel header.
  """
  @spec internal_name(t()) :: String.t()
  def internal_name(%__MODULE__{handle: handle}), do: NIF.spk_internal_name(handle)

  @doc """
  Query the state of `target` relative to `center` at ephemeris epoch
  `et_seconds` (TDB seconds past J2000).

  This is the primary query, matching the other language bindings: it resolves
  and chains segments as needed and returns both position and velocity. Returns
  `{:ok, state}` where `state` is a map with `:target`, `:center`,
  `:position_km` (a `{x, y, z}` tuple, km), `:velocity_km_s` (a `{vx, vy, vz}`
  tuple in km/s; for a type-2 segment it is the time derivative of the
  position Chebyshev expansion, as CSPICE `SPKE02` forms it), and `:frame`
  (the NAIF reference-frame id of the first segment the query evaluated,
  J2000/ICRF for standard kernels). Legs in different NAIF inertial frames
  (1-21) are rotated into that frame.

  `target` and `center` are body atoms (see module docs) or NAIF integer codes.

  Returns `{:error, {:invalid_body, body}}` for an unknown atom,
  `{:error, {:unknown_body, code}}` when a body is absent from the kernel,
  `{:error, {:no_segment_path, target, center}}` when no segment chain connects
  them, `{:error, {:non_inertial_frame_rotation, from, to}}` when a segment
  uses an unknown or non-inertial reference frame, and
  `{:error, {:nif_error, reason}}` when a chain exists but none covers
  the epoch or the path needs an unsupported segment type.

  ## Example

      {:ok, state} = Sidereon.Ephemeris.state(eph, :moon, :earth, 0.0)
  """
  @spec state(t(), body(), body(), number()) :: {:ok, state()} | {:error, state_error()}
  def state(%__MODULE__{handle: handle}, target, center, et_seconds) do
    with {:ok, target_code} <- resolve_body_code(target),
         {:ok, center_code} <- resolve_body_code(center),
         {:ok, et_seconds} <- Numbers.finite_float(et_seconds, on_error: fn _ -> {:invalid_input, :et_seconds} end) do
      spk_state(handle, target_code, center_code, et_seconds)
    end
  end

  @doc """
  `state/4` in a stated inertial frame, given by its NAIF number (1 to 21, see
  `inertial_frame_name/1`). The option `:frame` has to be stated; `state/4` answers in the
  frame of the kernel.

      {:ok, state} = Sidereon.Ephemeris.state(eph, :moon, :earth, 0.0, frame: 17)
  """
  @spec state(t(), body(), body(), number(), keyword()) :: {:ok, state()} | {:error, state_error()}
  @option_keys [:frame]
  def state(%__MODULE__{handle: handle}, target, center, et_seconds, opts) do
    with {:ok, target} <- resolve_body_code(target),
         {:ok, center} <- resolve_body_code(center),
         {:ok, et_seconds} <- et(et_seconds),
         {:ok, frame} <- frame(Keyword.fetch(opts, :frame)),
         do: NIF.spk_state_in_frame(handle, target, center, et_seconds, frame) |> state_result()
  end

  defp et(et_seconds), do: Numbers.finite_float(et_seconds, on_error: fn _ -> {:invalid_input, :et_seconds} end)

  defp frame({:ok, frame}), do: Numbers.integer(frame, :i32, on_error: fn _ -> {:invalid_option, :frame} end)
  defp frame(:error), do: {:error, {:missing_field, :frame}}

  @doc """
  The record at the start of the kernel: its type, the number of components of a summary,
  the internal name, the records of the first and last summary, the first free address, and
  the byte order.
  """
  @spec file_record(t()) :: file_record()
  def file_record(%__MODULE__{handle: handle}), do: NIF.spk_file_record(handle)

  @doc """
  Read the file record and the segments of a kernel without keeping it.

  With the bytes at hand, `evaluate_segment/4` evaluates one of the segments.
  """
  @spec read_directory(binary()) ::
          {:ok, %{file_record: file_record(), segments: [segment()]}} | {:error, {:parse_error, String.t()}}
  def read_directory(bytes) when is_binary(bytes) do
    case NIF.spk_directory(bytes) do
      {:ok, {record, segments}} -> {:ok, %{file_record: record, segments: segments}}
      {:error, reason} -> {:error, {:parse_error, reason}}
    end
  end

  @doc """
  Evaluate one stated segment of the kernel `bytes` at `et_seconds`, in the frame and
  relative to the center of that segment.

  `byte_order` is that of the file record. A data type without an evaluator is
  `{:error, {:unsupported_segment_type, type}}`. A segment without one of its keys is
  `{:error, {:missing_field, key}}`, and one with a value of another type
  `{:error, {:invalid_field, key}}`.
  """
  @spec evaluate_segment(binary(), :little_endian | :big_endian, segment(), number()) ::
          {:ok, %{position_km: vec3(), velocity_km_s: vec3()}} | {:error, state_error()}
  def evaluate_segment(bytes, byte_order, segment, et_seconds)
      when is_binary(bytes) and byte_order in [:little_endian, :big_endian] and is_map(segment) do
    with {:ok, et_seconds} <- et(et_seconds),
         {:ok, segment} <- segment_term(segment),
         {:ok, {position, velocity}} <-
           state_result(NIF.spk_segment_state(bytes, byte_order, segment, et_seconds)),
         do: {:ok, %{position_km: position, velocity_km_s: velocity}}
  end

  @segment_integers [:target, :center, :frame, :data_type, :start_address, :end_address]

  defp segment_term(segment) do
    keys = [:name, :start_et, :stop_et | @segment_integers]

    Enum.reduce_while(keys, {:ok, %{}}, fn key, {:ok, term} ->
      with {:ok, value} <- segment_field(segment, key),
           {:ok, value} <- segment_value(key, value) do
        {:cont, {:ok, Map.put(term, key, value)}}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp segment_field(segment, key) do
    with :error <- Map.fetch(segment, key), do: {:error, {:missing_field, key}}
  end

  defp segment_value(:name, value) when is_binary(value), do: {:ok, value}
  defp segment_value(:name, _value), do: {:error, {:invalid_field, :name}}

  defp segment_value(key, value) when key in @segment_integers,
    do: Numbers.integer(value, :i32, on_error: fn _ -> {:invalid_field, key} end)

  defp segment_value(key, value), do: Numbers.finite_float(value, on_error: fn _ -> {:invalid_field, key} end)

  @doc "The name of a built-in inertial frame, or `nil` for a number that is none."
  @spec inertial_frame_name(integer()) :: String.t() | nil
  def inertial_frame_name(frame) when is_integer(frame) do
    if frame in 1..21, do: NIF.spk_inertial_frame_name(frame)
  end

  @doc "The rotation from one built-in inertial frame to another, as three rows."
  @spec inertial_frame_rotation(integer(), integer()) :: {:ok, [vec3()]} | {:error, state_error()}
  def inertial_frame_rotation(from, to) do
    with {:ok, from} <- Numbers.integer(from, :i32, on_error: fn _ -> {:invalid_input, :from} end),
         {:ok, to} <- Numbers.integer(to, :i32, on_error: fn _ -> {:invalid_input, :to} end),
         do: NIF.spk_inertial_frame_rotation(from, to) |> state_result()
  end

  defmodule Kernels do
    @moduledoc """
    Several kernels with their load order.

    Where two kernels cover a body at an epoch, the one loaded later is used, and a path from
    the target to the center can lead through several of them. The set holds copies, so it is
    built once and used for every query.
    """

    use Sidereon.Validation.OptionKeys

    alias Sidereon.Ephemeris
    alias Sidereon.NIF

    @derive {Inspect, except: [:handle]}
    @enforce_keys [:handle, :count]
    defstruct [:handle, :count]

    @opaque t :: %__MODULE__{handle: reference(), count: pos_integer()}

    @doc "Build the set from kernels in their load order, the last with the highest priority."
    @spec new([Ephemeris.t()]) :: {:ok, t()} | {:error, :no_kernels | {:invalid_kernel, non_neg_integer()}}
    def new([]), do: {:error, :no_kernels}

    def new(kernels) when is_list(kernels) do
      case Enum.find_index(kernels, &(not is_struct(&1, Ephemeris))) do
        nil -> {:ok, %__MODULE__{handle: NIF.spk_kernels_new(Enum.map(kernels, & &1.handle)), count: length(kernels)}}
        index -> {:error, {:invalid_kernel, index}}
      end
    end

    @doc """
    `Sidereon.Ephemeris.state/4` over the set. The option `:frame` states an inertial frame
    by its NAIF number.
    """
    @spec state(t(), Ephemeris.body(), Ephemeris.body(), number(), keyword()) ::
            {:ok, Ephemeris.state()} | {:error, Ephemeris.state_error()}
    @option_keys [:frame]
    def state(%__MODULE__{handle: handle}, target, center, et_seconds, opts \\ []),
      do: Ephemeris.state_of_kernels(handle, target, center, et_seconds, Keyword.get(opts, :frame))
  end

  @doc false
  def state_of_kernels(handle, target, center, et_seconds, frame) do
    with {:ok, target} <- resolve_body_code(target),
         {:ok, center} <- resolve_body_code(center),
         {:ok, et_seconds} <- et(et_seconds),
         {:ok, frame} <- if(is_nil(frame), do: {:ok, nil}, else: frame({:ok, frame})),
         do: NIF.spk_kernels_state(handle, target, center, et_seconds, frame) |> state_result()
  end

  @doc """
  Like `state/4` but raises on failure.
  """
  @spec state!(t(), body(), body(), number()) :: state()
  def state!(%__MODULE__{} = ephemeris, target, center, et_seconds) do
    case state(ephemeris, target, center, et_seconds) do
      {:ok, state} ->
        state

      {:error, reason} ->
        raise ArgumentError, "could not compute ephemeris state: #{inspect(reason)}"
    end
  end

  @doc """
  Compute the position of `target` relative to `observer` at the given time.

  A position-only convenience over `state/4` that accepts a calendar epoch.
  Returns `{:ok, {x, y, z}}` in km in the J2000/ICRF reference frame, or
  `{:error, reason}`.

  The `target` and `observer` are body atoms (see module docs) or NAIF integer
  codes. The `datetime` can be a `DateTime`, a `NaiveDateTime`, or a Julian Date
  (TDB) as a float.

  ## Examples

      {:ok, {x, y, z}} = Sidereon.Ephemeris.position(eph, :moon, :earth, datetime)

      # Raw NAIF code (433 Eros) against a Horizons kernel:
      {:ok, {x, y, z}} = Sidereon.Ephemeris.position(eph, 20_000_433, :sun, jd_tdb)
  """
  @spec position(t(), body(), body(), epoch()) ::
          {:ok, vec3()} | {:error, position_error()}
  def position(%__MODULE__{} = ephemeris, target, observer, datetime) do
    with {:ok, et_seconds} <- to_et_seconds(datetime),
         {:ok, %{position_km: position}} <- state(ephemeris, target, observer, et_seconds) do
      {:ok, position}
    end
  end

  @doc """
  Like `position/4` but raises on failure.
  """
  @spec position!(t(), body(), body(), epoch()) :: vec3()
  def position!(%__MODULE__{} = ephemeris, target, observer, datetime) do
    case position(ephemeris, target, observer, datetime) do
      {:ok, position} ->
        position

      {:error, reason} ->
        raise ArgumentError, "could not compute ephemeris position: #{inspect(reason)}"
    end
  end

  # ------------------------------------------------------------------
  # Private helpers
  # ------------------------------------------------------------------

  @doc false
  def body_code(body), do: resolve_body_code(body)

  defp resolve_body_code(atom) when is_atom(atom) do
    case Map.fetch(@body_codes, atom) do
      {:ok, code} -> {:ok, code}
      :error -> {:error, {:invalid_body, atom}}
    end
  end

  defp resolve_body_code(code) when is_integer(code) and code in -2_147_483_648..2_147_483_647, do: {:ok, code}
  defp resolve_body_code(other), do: {:error, {:invalid_body, other}}

  defp spk_state(handle, target_code, center_code, et_seconds) do
    NIF.spk_state(handle, target_code, center_code, et_seconds) |> state_result()
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :spk_state, :nif_error)
  end

  defp state_result({:ok, _} = result), do: result
  defp state_result({:error, {:unknown_body, _code}} = error), do: error
  defp state_result({:error, {:no_segment_path, _target, _center}} = error), do: error
  defp state_result({:error, {:non_inertial_frame_rotation, _from, _to}} = error), do: error
  defp state_result({:error, {:unsupported_segment_type, _type}} = error), do: error
  defp state_result({:error, reason}), do: {:error, {:nif_error, reason}}

  # Convert a calendar epoch or Julian Date (TDB) to ephemeris seconds past
  # J2000 TDB.
  defp to_et_seconds(%module{} = datetime) when module in [DateTime, NaiveDateTime] do
    with {:ok, {{year, month, day}, {hour, minute, _second, _microsecond}} = utc} <-
           Terms.utc_datetime_nif_tuple(datetime, fn _ -> {:invalid_datetime, datetime} end) do
      if Calendar.ISO.valid_date?(year, month, day) and hour in 0..23 and minute in 0..59,
        do: et_from_utc(utc),
        else: {:error, {:invalid_datetime, datetime}}
    end
  end

  defp to_et_seconds(jd) when is_number(jd) do
    with {:ok, jd} <- Numbers.finite_float(jd, on_error: fn _ -> {:invalid_datetime, jd} end),
         do: NIF.tdb_jd_to_j2000_seconds(jd)
  end

  defp to_et_seconds(datetime), do: {:error, {:invalid_datetime, datetime}}

  defp et_from_utc({date, {hour, minute, second, microsecond}}) do
    NIF.utc_to_tdb_j2000_seconds(date, {hour, minute, second + microsecond / 1_000_000})
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :utc_to_tdb_j2000_seconds, :nif_error)
  end
end

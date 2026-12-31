defmodule Sidereon.GNSS.Geometry do
  @moduledoc """
  Satellite-geometry and mission-planning layer above the GNSS observables:
  from a static receiver position and an ephemeris, answer the three planning
  questions: which satellites are visible, how good is the geometry (dilution of
  precision), and when does each satellite rise and set.

  This module solves no positioning problem; it reads satellite states through
  `Sidereon.GNSS.Observables` and applies standard textbook GNSS geometry.

  ## Sources and satellites

  The source is any ephemeris source (`t:Sidereon.GNSS.EphemerisSource.t/0`), and
  epochs are read in its time scale. A query looks at the satellites that the source
  has records of, or at those of `:satellites`. An
  `Sidereon.GNSS.EphemerisSource.Function` lists no satellites, so `:satellites` is
  required for it, else `{:error, {:missing_field, :satellites}}`; the function runs in
  the calling process. A satellite without a state at an instant is not visible then.

  ## Visibility

  A satellite is *visible* when its topocentric elevation is at or above an
  elevation mask. Azimuth and elevation come from `Sidereon.GNSS.Observables`, which
  rotates the receiver-to-satellite line of sight into the local east-north-up
  (ENU) frame at the receiver's geodetic latitude/longitude. An undefined
  frame at the geocentre returns `{:error, :invalid_geometry_input}` from
  visibility, DOP, series and pass queries.

  ## Dilution of precision (DOP)

  Dilution of precision summarises how the receiver-to-satellite geometry maps
  range-measurement noise into solution uncertainty. From a design (geometry)
  matrix `G` whose rows are the line-of-sight unit vectors plus a receiver-clock
  column, and an optional diagonal weight matrix `W`, the cofactor matrix is

      Q = (G^T W G)^-1

  a 4x4 symmetric matrix ordered `[x, y, z, clock]`. The position block is in
  ECEF metres and the clock state is in the same length unit as the ranges.

  ### Sign and column convention

  Each row is `[-e_x, -e_y, -e_z, 1]`, where `e` is the **ECEF** receiver-to-
  satellite unit line of sight (the partial derivative of the predicted range
  with respect to the receiver position is `-e`; the clock column is `+1`). The
  geometry matrix is therefore built in ECEF, exactly as
  `Sidereon.GNSS.Positioning` builds it; the horizontal/vertical split is taken
  *after* inverting, by rotating the 3x3 position block into the local ENU frame
  at the receiver's geodetic latitude/longitude:

      R = [[-sin l,         cos l,        0   ],
           [-sin p cos l,  -sin p sin l,  cos p],
           [ cos p cos l,   cos p sin l,  sin p]]

  with `p` the geodetic latitude and `l` the longitude (radians); the rotated
  block is `Q_enu = R Q_pos R^T`. The DOP scalars are then

    * `pdop = sqrt(qE + qN + qU)` (the ENU position block),
    * `hdop = sqrt(qE + qN)`,
    * `vdop = sqrt(qU)`,
    * `tdop = sqrt(Q[3][3])` (the clock variance),
    * `gdop = sqrt(Q[0][0] + Q[1][1] + Q[2][2] + Q[3][3])` (the cofactor trace,
      which is rotation invariant, so it equals the ENU-frame trace).

  ### Weights

  The default is the unweighted geometric DOP (`W = I`), the standard textbook
  cofactor `(G^T G)^-1`. An elevation weighting (`weights: :elevation`, with
  `w = sin^2(elevation)`) is also available; it reproduces the weighting that a
  least-squares positioning solve applies, and is what lets the DOP here be
  cross-checked component-for-component against `Sidereon.GNSS.Positioning`'s
  reported DOP for the same satellite set and epoch.

  ### Limitation

  This is a single-receiver-clock (single-system) DOP. A mixed-constellation
  geometry with one receiver clock per system (extra clock columns) is out of
  scope; restrict the visible set to one system (e.g. `systems: ["G"]`) for a
  well-posed DOP.

  ## Passes

  A *pass* is a contiguous interval over which a satellite stays above the mask.
  Rise and set are detected by threshold-crossing on the sampled elevation, so
  they are resolved only to the sampling step `step_seconds`: a finer step gives
  finer rise/set epochs.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.Constants
  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Core.Types
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.Ionosphere.Numeric
  alias Sidereon.GNSS.Time
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.NifCallback
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.Terms

  require Sidereon.NifCallback

  @visible_keys [:elevation_mask_deg, :extrapolate, :satellites, :systems]
  @dop_keys [:light_time, :weights | @visible_keys]

  @type receiver ::
          {number(), number(), number()} | %{x_m: number(), y_m: number(), z_m: number()}

  @type visible_sat :: %{
          satellite_id: String.t(),
          elevation_deg: float(),
          azimuth_deg: float()
        }

  @type dop_result :: %{
          gdop: float(),
          pdop: float(),
          hdop: float(),
          vdop: float(),
          tdop: float(),
          n_satellites: non_neg_integer(),
          satellites: [String.t()]
        }

  @typedoc "A line of sight in ECEF, from the receiver to the satellite and of unit length, with its weight."
  @type row :: {{number(), number(), number()}, number()}

  @typedoc "The rows of a 3x3 matrix."
  @type mat3 :: [[float()]]

  @type option_error :: {:invalid_option, atom()} | {:incompatible_options, [atom()]} | {:missing_field, :satellites}

  @typedoc "The input that the calculation refuses, and why."
  @type input_error :: {:invalid_input, String.t(), String.t()}

  @type geometry_error ::
          :invalid_receiver
          | :invalid_geometry_input
          | :invalid_epoch
          | :outside_coverage
          | :too_few_satellites
          | :singular_geometry
          | :invalid_source
          | :too_many_samples
          | option_error()
          | input_error()
          | Sidereon.argument_error()

  # --- visibility -----------------------------------------------------------

  @doc """
  List the satellites visible from `receiver` at `epoch`, above the elevation
  mask, sorted by elevation descending.

  ## Options

    * `:elevation_mask_deg` - minimum elevation in degrees (default `5.0`); a
      satellite is included iff its elevation is at or above this value.
    * `:systems` - keep only these constellations, given as leading-letter
      strings (e.g. `["G"]` for GPS, `["G", "E"]` for GPS + Galileo). Default:
      keep all systems. An empty list is refused.
    * `:satellites` - look only at these satellites, given as ids such as `"G05"`.
      Default: all that the source has records of. A function of the caller lists none, so
      they are required for it, else `{:error, {:missing_field, :satellites}}`. An empty list
      is refused. A satellite named twice returns
      `{:error, {:invalid_input, "satellites", "G05 is named twice"}}`.
    * `:extrapolate` - allow an `epoch` outside the records that a precise source has
      of the satellites looked at, up to 900 s. Default `false`:
      `{:error, :outside_coverage}`.

  Returns a list of `%{satellite_id, elevation_deg, azimuth_deg}` or a tagged
  error for malformed input. Never raises.
  """
  @spec visible(EphemerisSource.t(), receiver(), NaiveDateTime.t(), keyword()) ::
          [visible_sat()] | {:error, geometry_error()}
  @option_keys @visible_keys
  def visible(source, receiver, %NaiveDateTime{} = epoch, opts \\ []) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, rx} <- Types.normalize_ecef(receiver),
         {:ok, selection} <- selection(opts),
         {:ok, t_rx} <- Time.epoch_to_j2000_seconds_fractional(epoch),
         {:ok, rows} <- NifCallback.call(NIF.geometry_visible(source, rx, t_rx, selection)) do
      Enum.map(rows, fn {sat_id, elevation_deg, azimuth_deg} ->
        %{
          satellite_id: sat_id,
          elevation_deg: elevation_deg,
          azimuth_deg: azimuth_deg
        }
      end)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geometry_visible)
  end

  # --- dilution of precision ------------------------------------------------

  @doc """
  Dilution of precision for the visible satellites at `epoch`.

  Builds the geometry matrix from the visible satellites' ECEF line-of-sight
  unit vectors (rows `[-e_x, -e_y, -e_z, 1]`), forms `Q = (G^T W G)^-1`, rotates
  the position block into ENU, and returns all five DOP scalars plus the
  satellite count and ids.

  ## Options

  In addition to the `visible/4` options (`:elevation_mask_deg`, `:systems`,
  `:extrapolate`):

    * `:weights` - `:unit` (default, `W = I`, the standard geometric DOP) or
      `:elevation` (`w = sin^2(elevation)`, the least-squares weighting).
    * `:light_time` - apply the light-time / Sagnac line-of-sight corrections
      when forming the geometry (default `false`, the planning value). Set
      `true` to match a converged positioning geometry exactly.
    * `:satellites` - an explicit list of satellite ids to use instead of the
      satellites of the source. Those above the elevation mask with a state at
      `epoch` are used, in the order of the list. An empty list is refused.
      A satellite named twice returns
      `{:error, {:invalid_input, "satellites", "G05 is named twice"}}`, and `:systems`
      beside the list `{:error, {:incompatible_options, [:satellites, :systems]}}`.

  Returns `%{gdop, pdop, hdop, vdop, tdop, n_satellites, satellites}` or a
  tagged error: `{:error, :invalid_receiver}`, `{:error, :too_few_satellites}`
  (fewer than four usable directions), `{:error, :singular_geometry}`, or
  `{:error, :outside_coverage}`, or `{:error, {:invalid_option, key}}`. Never
  raises.
  """
  @spec dop(EphemerisSource.t(), receiver(), NaiveDateTime.t(), keyword()) ::
          dop_result() | {:error, geometry_error()}
  @option_keys @dop_keys
  def dop(source, receiver, %NaiveDateTime{} = epoch, opts \\ []) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, rx} <- Types.normalize_ecef(receiver),
         {:ok, selection, settings} <- dop_options(opts),
         {:ok, t_rx} <- Time.epoch_to_j2000_seconds_fractional(epoch),
         {:ok, geometry} <- NifCallback.call(NIF.geometry_dop(source, rx, t_rx, selection, settings)) do
      dop_result(geometry)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geometry_dop)
  end

  defp dop_result({scalars, ids}) do
    scalars |> dop_map() |> Map.merge(%{n_satellites: length(ids), satellites: ids})
  end

  # --- time series ----------------------------------------------------------

  @doc """
  Per-epoch dilution of precision over a time window.

  Samples `{t0, t1}` (inclusive of `t0`, up to and including `t1`) every
  `step_seconds` and computes `dop/4` at each sample. Returns a list of
  `%{epoch, gdop, pdop, hdop, vdop, tdop, n_satellites, satellites}` for the
  epochs whose geometry yields a finite DOP; epochs with too few satellites or a
  singular geometry are skipped. A window that ends before it starts returns
  `{:error, :invalid_geometry_input}`.

  `opts` are the `dop/4` options, with `:extrapolate` for both ends of the window, and

    * `:max_samples` - the most samples that the window may hold, its end included where
      the steps fall short of it. Its default fills 64 GiB of memory. A longer window is
      `{:error, :too_many_samples}` before any sample is evaluated.
  """
  @spec dop_series(
          EphemerisSource.t(),
          receiver(),
          {NaiveDateTime.t(), NaiveDateTime.t()},
          pos_integer(),
          keyword()
        ) ::
          [map()] | {:error, geometry_error()}
  @option_keys [:max_samples | @dop_keys]
  def dop_series(source, receiver, {t0, t1}, step_seconds, opts \\ []) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, rx} <- Types.normalize_ecef(receiver),
         {:ok, selection, settings} <- dop_options(opts),
         {:ok, series} <- series({t0, t1}, step_seconds, opts),
         {:ok, points} <- NifCallback.call(NIF.geometry_dop_series(source, rx, series, selection, settings)) do
      Enum.map(points, fn {step_index, scalars, ids} ->
        {scalars, ids} |> dop_result() |> Map.put(:epoch, sample_epoch(t0, step_index, step_seconds))
      end)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geometry_dop_series)
  end

  @doc """
  Per-epoch count of visible satellites over a time window.

  Samples `{t0, t1}` every `step_seconds` and returns a list of
  `%{epoch, n_visible}`. A window that ends before it starts returns
  `{:error, :invalid_geometry_input}`. `opts` are the
  `visible/4` options, with `:extrapolate` for both ends of the window, and
  `:max_samples` as for `dop_series/5`.
  """
  @spec visibility_series(
          EphemerisSource.t(),
          receiver(),
          {NaiveDateTime.t(), NaiveDateTime.t()},
          pos_integer(),
          keyword()
        ) ::
          [%{epoch: NaiveDateTime.t(), n_visible: non_neg_integer()}]
          | {:error, geometry_error()}
  @option_keys [:max_samples | @visible_keys]
  def visibility_series(source, receiver, {t0, t1}, step_seconds, opts \\ []) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, rx} <- Types.normalize_ecef(receiver),
         {:ok, selection} <- selection(opts),
         {:ok, series} <- series({t0, t1}, step_seconds, opts),
         {:ok, points} <- NifCallback.call(NIF.geometry_visibility_series(source, rx, series, selection)) do
      Enum.map(points, fn {step_index, n_visible} ->
        %{epoch: sample_epoch(t0, step_index, step_seconds), n_visible: n_visible}
      end)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geometry_visibility_series)
  end

  # --- passes ---------------------------------------------------------------

  @doc """
  Rise / peak / set passes for each satellite over a time window.

  Samples `{t0, t1}` every `step_seconds` and, for each satellite, splits the
  samples into contiguous runs above the elevation mask. Each run is one pass:

      %{
        satellite_id: String.t(),
        rise_epoch: NaiveDateTime.t(),
        set_epoch: NaiveDateTime.t(),
        peak_elevation_deg: float(),
        peak_epoch: NaiveDateTime.t()
      }

  `rise_epoch` is the first sample above the mask and `set_epoch` the last; both
  are resolved only to the sampling step (the true crossing lies within one
  `step_seconds` of the reported epoch). A satellite already above the mask at
  `t0`, or still above it at `t1`, yields a pass clamped to the window. `opts`
  are the options of `visibility_series/5`.
  """
  @spec passes(
          EphemerisSource.t(),
          receiver(),
          {NaiveDateTime.t(), NaiveDateTime.t()},
          pos_integer(),
          keyword()
        ) ::
          [map()] | {:error, geometry_error()}
  @option_keys [:max_samples | @visible_keys]
  def passes(source, receiver, {t0, t1}, step_seconds, opts \\ []) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, rx} <- Types.normalize_ecef(receiver),
         {:ok, selection} <- selection(opts),
         {:ok, series} <- series({t0, t1}, step_seconds, opts),
         {:ok, passes} <- NifCallback.call(NIF.geometry_passes(source, rx, series, selection)) do
      Enum.map(passes, fn {sat_id, rise_step, set_step, peak_elevation_deg, peak_step} ->
        %{
          satellite_id: sat_id,
          rise_epoch: sample_epoch(t0, rise_step, step_seconds),
          set_epoch: sample_epoch(t0, set_step, step_seconds),
          peak_elevation_deg: peak_elevation_deg,
          peak_epoch: sample_epoch(t0, peak_step, step_seconds)
        }
      end)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geometry_passes)
  end

  # --- direct line-of-sight DOP --------------------------------------------

  @doc """
  Dilution of precision from explicit line-of-sight rows, with an explicit
  east-north-up convention for the horizontal/vertical split.

  `rows` is a list of `{{e_x, e_y, e_z}, weight}` entries: `e` is the ECEF
  receiver-to-satellite unit line of sight (at least four, unit length) and
  `weight` the non-negative diagonal of `W`. `receiver_lat_rad`/
  `receiver_lon_rad` are the receiver geodetic latitude/longitude in radians.

  `convention` is `:geodetic_normal` (the default DOP path) or
  `:geocentric_radial`, which rotates the position block into the
  geocentric-radial ENU instead, changing only HDOP/VDOP (GDOP/PDOP/TDOP are
  identical between conventions).

  Returns `{:ok, %{gdop:, pdop:, hdop:, vdop:, tdop:}}` or `{:error, reason}`.
  """
  @spec dop_with_convention([row()], number(), number(), :geodetic_normal | :geocentric_radial) ::
          {:ok, %{gdop: float(), pdop: float(), hdop: float(), vdop: float(), tdop: float()}}
          | {:error, atom() | input_error()}
  def dop_with_convention(rows, receiver_lat_rad, receiver_lon_rad, convention \\ :geodetic_normal)
      when is_list(rows) and convention in [:geodetic_normal, :geocentric_radial] do
    with {:ok, rows, lat, lon} <- rows_at(rows, receiver_lat_rad, receiver_lon_rad),
         {:ok, scalars} <- NIF.geometry_dop_with_convention(rows, lat, lon, convention) do
      {:ok, dop_map(scalars)}
    end
  end

  @doc """
  The cofactor matrix `Q = (G^T W G)^-1` of lines of sight, from which the dilution
  of precision is read.

  `rows`, the place of the receiver and `convention` are those of
  `dop_with_convention/4`, and `Q` comes from the same evaluation. Returns
  `{:ok, %{state: q, position_ecef: block, position_enu: block}}` with `state` the four
  rows in the order `[x, y, z, clock]`, `position_ecef` its position block and
  `position_enu` that block in the axes east, north and up of `convention`.
  """
  @spec cofactor([row()], number(), number(), :geodetic_normal | :geocentric_radial) ::
          {:ok, %{state: [[float()]], position_ecef: mat3(), position_enu: mat3()}}
          | {:error, atom() | input_error()}
  def cofactor(rows, receiver_lat_rad, receiver_lon_rad, convention \\ :geodetic_normal)
      when convention in [:geodetic_normal, :geocentric_radial] do
    with {:ok, rows, lat, lon} <- rows_at(rows, receiver_lat_rad, receiver_lon_rad),
         {:ok, {state, ecef, enu}} <- NIF.geometry_cofactor(rows, lat, lon, convention) do
      {:ok, %{state: state, position_ecef: ecef, position_enu: enu}}
    end
  end

  @doc """
  The covariance of a position in square metres from lines of sight.

  `range_variance_scale_m2` multiplies the cofactor of `cofactor/4`: with weights of one
  and one standard deviation for all pseudoranges it is the square of that deviation in
  metres, and with weights that are inverse variances it is `1.0`. Returns
  `{:ok, %{ecef_m2: matrix, enu_m2: matrix}}`, the second in the axes east, north and up
  at the geodetic latitude and longitude of the receiver.
  """
  @spec position_covariance([row()], number(), number(), number()) ::
          {:ok, %{ecef_m2: mat3(), enu_m2: mat3()}} | {:error, atom() | input_error()}
  def position_covariance(rows, receiver_lat_rad, receiver_lon_rad, range_variance_scale_m2) do
    with {:ok, rows, lat, lon} <- rows_at(rows, receiver_lat_rad, receiver_lon_rad),
         {:ok, scale} <- finite(range_variance_scale_m2, "range_variance_scale_m2"),
         {:ok, {ecef, enu}} <- NIF.geometry_position_covariance_m2(rows, lat, lon, scale) do
      {:ok, %{ecef_m2: ecef, enu_m2: enu}}
    end
  end

  @doc """
  The horizontal confidence ellipse of a position from lines of sight.

  The arguments are those of `position_covariance/4` and `confidence`, a probability in
  `[0, 1)`. The axes are scaled by the quantile of the chi-square distribution with two
  degrees of freedom. `azimuth_rad` is the direction of the major axis, counted from
  east towards north. `Sidereon.Covariance.error_ellipse_2x2/2` takes a covariance
  instead of lines of sight.
  """
  @spec error_ellipse([row()], number(), number(), number(), number()) ::
          {:ok,
           %{
             confidence: float(),
             chi_square_scale: float(),
             semi_major_m: float(),
             semi_minor_m: float(),
             azimuth_rad: float()
           }}
          | {:error, atom() | input_error()}
  def error_ellipse(rows, receiver_lat_rad, receiver_lon_rad, range_variance_scale_m2, confidence) do
    with {:ok, rows, lat, lon} <- rows_at(rows, receiver_lat_rad, receiver_lon_rad),
         {:ok, scale} <- finite(range_variance_scale_m2, "range_variance_scale_m2"),
         {:ok, confidence} <- finite(confidence, "confidence"),
         {:ok, {confidence, chi_square_scale, semi_major, semi_minor, azimuth}} <-
           NIF.geometry_error_ellipse(rows, lat, lon, scale, confidence) do
      {:ok,
       %{
         confidence: confidence,
         chi_square_scale: chi_square_scale,
         semi_major_m: semi_major,
         semi_minor_m: semi_minor,
         azimuth_rad: azimuth
       }}
    end
  end

  @doc """
  The dilution of precision of design rows of the caller.

  Each entry of `rows` is `{columns, weight}`. The columns of a row are the partial
  derivatives with respect to one, two or three position coordinates, followed by that
  with respect to the clock, so `[-e_x, -e_y, -e_z, 1.0]` for a line of sight `e`. All
  rows have as many columns. `rotation` holds the rows of the 3x3 rotation of the
  position before the horizontal and vertical parts are read: `ecef_to_enu_rotation/2`
  for ECEF rows, the identity for a local frame.
  """
  @spec dop_from_design_rows([{[number()], number()}], [[number()]]) ::
          {:ok, %{gdop: float(), pdop: float(), hdop: float(), vdop: float(), tdop: float()}}
          | {:error, atom() | input_error()}
  def dop_from_design_rows(rows, rotation) do
    with {:ok, columns, weights, dimension, rotation} <- design_rows(rows, rotation),
         {:ok, scalars} <- NIF.geometry_dop_from_design_rows(columns, weights, dimension, rotation) do
      {:ok, dop_map(scalars)}
    end
  end

  @doc """
  The cofactor matrix of design rows of the caller.

  The arguments are those of `dop_from_design_rows/2`. Returns
  `{:ok, %{state: q, position: block, position_rotated: block}}`, the blocks with zeros
  for coordinates that the rows do not have.
  """
  @spec cofactor_from_design_rows([{[number()], number()}], [[number()]]) ::
          {:ok, %{state: [[float()]], position: mat3(), position_rotated: mat3()}}
          | {:error, atom() | input_error()}
  def cofactor_from_design_rows(rows, rotation) do
    with {:ok, columns, weights, dimension, rotation} <- design_rows(rows, rotation),
         {:ok, {state, position, rotated}} <-
           NIF.geometry_cofactor_from_design_rows(columns, weights, dimension, rotation) do
      {:ok, %{state: state, position: position, position_rotated: rotated}}
    end
  end

  @doc """
  The rotation from ECEF to the axes east, north and up at a geodetic latitude and
  longitude in radians, as the rows of a matrix.
  """
  @spec ecef_to_enu_rotation(number(), number()) :: {:ok, mat3()} | {:error, :invalid_receiver}
  def ecef_to_enu_rotation(lat_rad, lon_rad) do
    with {:ok, lat, lon} <- place(lat_rad, lon_rad), do: NIF.geometry_ecef_to_enu_rotation(lat, lon)
  end

  @doc """
  A position covariance in ECEF, in square metres, rotated to the axes east, north and
  up at a geodetic latitude and longitude in radians.
  """
  @spec rotate_covariance_ecef_to_enu([[number()]], number(), number()) ::
          {:ok, mat3()} | {:error, :invalid_receiver | input_error()}
  def rotate_covariance_ecef_to_enu(covariance_ecef_m2, lat_rad, lon_rad) do
    with {:ok, covariance} <- mat3(covariance_ecef_m2, "covariance_ecef_m2"),
         {:ok, lat, lon} <- place(lat_rad, lon_rad) do
      NIF.geometry_rotate_covariance_ecef_to_enu_m2(covariance, lat, lon)
    end
  end

  # --- rotation of the Earth during the flight of a signal -------------------

  @doc """
  The position of a satellite at the emission of a signal, in the Earth-fixed frame of
  its reception.

  `position_ecef_m` is the position in the Earth-fixed frame of the emission, and the
  frame turns during `signal_flight_time_s`. The predictions and solves apply this
  correction themselves.

  ## Options

    * `:earth_rotation_rate_rad_s` - the rate of the rotation, default that of WGS 84,
      `7.2921151467e-5`.
  """
  @spec sagnac_rotate_ecef_m(receiver(), number(), keyword()) ::
          {:ok, {float(), float(), float()}} | {:error, term()}
  @option_keys [:earth_rotation_rate_rad_s]
  def sagnac_rotate_ecef_m(position_ecef_m, signal_flight_time_s, opts \\ []) do
    with {:ok, position} <- Types.normalize_ecef(position_ecef_m, :invalid_satellite),
         {:ok, flight_time} <- finite(signal_flight_time_s, "signal_flight_time_s"),
         {:ok, rate} <- stated_number(opts, :earth_rotation_rate_rad_s, Constants.omega_e_dot_rad_s()) do
      {:ok, NIF.geometry_sagnac_rotate_ecef_m(position, flight_time, rate)}
    end
  end

  @doc """
  The distance from a satellite to a receiver in metres, with the rotation of the Earth
  during the flight of the signal to first order, as `geodist` of RTKLIB forms it.

  The satellite is in the Earth-fixed frame of the emission, the receiver in that of the
  reception. `sagnac_rotate_ecef_m/3` rotates the position itself.

  ## Options

    * `:earth_rotation_rate_rad_s` - as for `sagnac_rotate_ecef_m/3`.
    * `:speed_of_light_m_s` - a positive number, default `299_792_458.0`.
  """
  @spec sagnac_range_m(receiver(), receiver(), keyword()) :: {:ok, float()} | {:error, term()}
  @option_keys [:earth_rotation_rate_rad_s, :speed_of_light_m_s]
  def sagnac_range_m(satellite_ecef_m, receiver_ecef_m, opts \\ []) do
    with {:ok, satellite} <- Types.normalize_ecef(satellite_ecef_m, :invalid_satellite),
         {:ok, receiver} <- Types.normalize_ecef(receiver_ecef_m),
         {:ok, rate} <- stated_number(opts, :earth_rotation_rate_rad_s, Constants.omega_e_dot_rad_s()),
         {:ok, speed} <- stated_number(opts, :speed_of_light_m_s, Constants.speed_of_light_m_s()),
         :ok <- if(speed > 0.0, do: :ok, else: {:error, {:invalid_option, :speed_of_light_m_s}}) do
      {:ok, NIF.geometry_sagnac_range_m(satellite, receiver, rate, speed)}
    end
  end

  defp stated_number(opts, key, default) do
    Numbers.finite_float(Keyword.get(opts, key, default), on_error: fn _ -> {:invalid_option, key} end)
  end

  defp finite(value, field) do
    Numbers.finite_float(value, on_error: fn _ -> {:invalid_input, field, "not a finite number"} end)
  end

  defp place(lat_rad, lon_rad) do
    with {:ok, {lat, lon}} <- Numbers.finite_pair({lat_rad, lon_rad}, on_error: fn _ -> :invalid_receiver end),
         do: {:ok, lat, lon}
  end

  defp rows_at(rows, lat_rad, lon_rad) do
    with {:ok, lat, lon} <- place(lat_rad, lon_rad),
         {:ok, rows} <- each(rows, "rows", "expected {{x, y, z}, weight}", &row/1),
         do: {:ok, rows, lat, lon}
  end

  defp row({{_, _, _} = direction, weight}) do
    with {:ok, direction} <- Numbers.finite_vec3(direction),
         {:ok, weight} <- Numbers.finite_float(weight),
         do: {:ok, {direction, weight}}
  end

  defp row(_other), do: :error

  defp design_rows(rows, rotation) do
    with {:ok, rows} <- each(rows, "rows", "expected {[number], weight}", &design_row/1),
         {columns, weights} = Enum.unzip(rows),
         {:ok, dimension} <- position_dimension(columns),
         {:ok, rotation} <- mat3(rotation, "rotation"),
         do: {:ok, columns, weights, dimension, rotation}
  end

  defp design_row({[_ | _] = columns, weight}) do
    with {:ok, columns} <- Numbers.finite_float_list(columns),
         {:ok, weight} <- Numbers.finite_float(weight),
         do: {:ok, {columns, weight}}
  end

  defp design_row(_other), do: :error

  defp position_dimension([first | _]) when length(first) in 2..4, do: {:ok, length(first) - 1}
  defp position_dimension([]), do: {:error, :too_few_satellites}

  defp position_dimension(_columns),
    do: {:error, {:invalid_input, "rows", "expected one to three position columns and the clock"}}

  defp mat3([a, b, c], field) do
    with {:ok, [a, b, c]} <-
           each([a, b, c], field, "expected three rows of three numbers", &(&1 |> to_tuple() |> Numbers.finite_vec3())),
         do: {:ok, {a, b, c}}
  end

  defp mat3(_other, field), do: {:error, {:invalid_input, field, "expected three rows of three numbers"}}

  defp to_tuple(row) when is_list(row), do: List.to_tuple(row)
  defp to_tuple(row), do: row

  # Every value as `decode` reads it, or the refusal of the field.
  defp each(values, field, expected, decode) when is_list(values) do
    values
    |> Enum.reduce_while([], fn value, decoded ->
      case decode.(value) do
        {:ok, value} -> {:cont, [value | decoded]}
        _refused -> {:halt, :refused}
      end
    end)
    |> case do
      :refused -> {:error, {:invalid_input, field, expected}}
      decoded -> {:ok, Enum.reverse(decoded)}
    end
  end

  defp each(_values, field, expected, _decode), do: {:error, {:invalid_input, field, expected}}

  # --- linear algebra (4x4 cofactor inverse) --------------------------------

  @doc """
  Explicit 4x4 cofactor (adjugate / determinant) inverse.

  `a` is a 4x4 matrix as a tuple of four 4-tuples. Returns `{:ok, inverse}` (same
  shape) or `:singular` when the determinant is exactly zero. The `(i, j)`
  cofactor is `(-1)^(i+j)` times the `(i, j)` minor; the inverse is the transpose
  of the cofactor matrix over the determinant, so `inv[j][i] = cofactor(i, j) / det`.
  """
  @spec inv4(tuple()) :: {:ok, tuple()} | :singular
  def inv4(a) do
    NIF.geometry_inv4(a)
  end

  @doc """
  Compute receiver-to-satellite `{azimuth_rad, elevation_rad}` using RTKLIB's
  ECEF-to-ENU rotation. Undefined angles return the same tagged error as
  `try_azimuth_elevation_rtklib/2`.
  """
  @spec azimuth_elevation_rtklib(receiver(), receiver()) :: {float(), float()} | {:error, term()}
  def azimuth_elevation_rtklib(receiver, satellite) do
    {:ok, rx} = Types.normalize_ecef(receiver)
    {:ok, sat} = Types.normalize_ecef(satellite)
    NIF.geometry_azimuth_elevation_rtklib(rx, sat)
  end

  @doc """
  Compute receiver-to-satellite RTKLIB azimuth and elevation in radians.

  Returns `{:ok, {azimuth_rad, elevation_rad}}` for defined angles and
  `{:error, {:invalid_input, field, reason}}` when the angles are undefined.
  Coincident positions report the field `"satellite"` and reason
  `"coincident with receiver"`.
  """
  @spec try_azimuth_elevation_rtklib(receiver(), receiver()) ::
          {:ok, {float(), float()}}
          | {:error, {:invalid_input, String.t(), String.t()} | :invalid_receiver | :invalid_satellite}
  def try_azimuth_elevation_rtklib(receiver, satellite) do
    with {:ok, rx} <- Types.normalize_ecef(receiver),
         {:ok, sat} <- Types.normalize_ecef(satellite, :invalid_satellite) do
      NIF.geometry_try_azimuth_elevation_rtklib(rx, sat)
    end
  end

  @doc """
  Compute single-clock ENU dilution of precision using RTKLIB's scaled-pivot LU
  over `{azimuth_rad, elevation_rad}` pairs in observation order.

  Every DOP is zero when fewer than four satellites pass the elevation mask, when the normal
  matrix is singular, and when a DOP is beyond the range of a double.
  """
  @spec dop_rtklib([{number(), number()} | [number()]], number()) ::
          %{gdop: float(), pdop: float(), hdop: float(), vdop: float(), tdop: float()}
  def dop_rtklib(azimuth_elevation_rad, elevation_mask_rad) when is_list(azimuth_elevation_rad) do
    NIF.geometry_dop_rtklib(angle_pairs(azimuth_elevation_rad), elevation_mask_rad / 1.0) |> dop_map()
  end

  @doc "Compute RTKLIB DOP from angles in radians, reporting insufficient or singular geometry as an error."
  @spec try_dop_rtklib([{number(), number()} | [number()]], number()) ::
          {:ok, %{gdop: float(), pdop: float(), hdop: float(), vdop: float(), tdop: float()}}
          | {:error, :too_few_satellites | :singular_geometry | {:invalid_input, String.t(), String.t()}}
  def try_dop_rtklib(azimuth_elevation_rad, elevation_mask_rad) do
    with {:ok, mask} <- checked_angle(elevation_mask_rad, "elevation_mask_rad"),
         {:ok, pairs} <- checked_pairs(azimuth_elevation_rad, []),
         {:ok, values} <- NIF.geometry_try_dop_rtklib(pairs, mask) do
      {:ok, dop_map(values)}
    end
  end

  defp checked_pairs([], acc), do: {:ok, Enum.reverse(acc)}
  defp checked_pairs([[az, el] | rest], acc), do: checked_pairs([{az, el} | rest], acc)

  defp checked_pairs([{az, el} | rest], acc) do
    with {:ok, az} <- checked_angle(az, "azimuth_rad"),
         {:ok, el} <- checked_angle(el, "elevation_rad") do
      checked_pairs(rest, [{az, el} | acc])
    end
  end

  defp checked_pairs(_, _), do: {:error, {:invalid_input, "azimuth_elevation_rad", "expected angle pairs"}}

  defp checked_angle(value, field) do
    case Numeric.float(value) do
      {:ok, _} = number -> number
      {:out_of_range, _} -> {:error, {:invalid_input, field, "out_of_range"}}
      :not_a_number -> {:error, {:invalid_input, field, "float_parse"}}
    end
  end

  defp angle_pairs(pairs) do
    Enum.map(pairs, fn
      {az, el} -> {az / 1.0, el / 1.0}
      [az, el] -> {az / 1.0, el / 1.0}
    end)
  end

  defp dop_map({gdop, pdop, hdop, vdop, tdop}) do
    %{gdop: gdop, pdop: pdop, hdop: hdop, vdop: vdop, tdop: tdop}
  end

  # --- option and time helpers ---------------------------------------------

  defp dop_options(opts) do
    with :ok <- one_choice(opts),
         {:ok, selection} <- selection(opts),
         {:ok, weighting} <- weighting(Keyword.get(opts, :weights, :unit)),
         {:ok, light_time?} <- boolean(opts, :light_time) do
      {:ok, selection, %{weighting: weighting, light_time: light_time?}}
    end
  end

  # A stated set of satellites is no scan over systems.
  defp one_choice(opts) do
    if Keyword.has_key?(opts, :satellites) and Keyword.has_key?(opts, :systems),
      do: {:error, {:incompatible_options, [:satellites, :systems]}},
      else: :ok
  end

  defp selection(opts) do
    default = CoreDefaults.get(:visibility, :elevation_mask_deg)

    with {:ok, mask} <- stated_number(opts, :elevation_mask_deg, default),
         {:ok, systems} <- strings(opts, :systems),
         {:ok, satellites} <- strings(opts, :satellites),
         {:ok, extrapolate?} <- boolean(opts, :extrapolate) do
      {:ok, %{elevation_mask_deg: mask, systems: systems, satellites: satellites, extrapolate: extrapolate?}}
    end
  end

  defp strings(opts, key) do
    case Keyword.fetch(opts, key) do
      :error -> {:ok, nil}
      {:ok, [_ | _] = values} -> if strings?(values), do: {:ok, values}, else: {:error, {:invalid_option, key}}
      {:ok, _other} -> {:error, {:invalid_option, key}}
    end
  end

  defp strings?(values), do: List.improper?(values) == false and Enum.all?(values, &is_binary/1)

  defp weighting(weights) when weights in [:unit, :elevation], do: {:ok, weights}
  defp weighting(_weights), do: {:error, {:invalid_option, :weights}}

  defp boolean(opts, key), do: Terms.boolean(Keyword.get(opts, key, false), fn _ -> {:invalid_option, key} end)

  defp series({t0, t1}, step_seconds, opts) do
    with {:ok, step_seconds} <- positive(step_seconds, :step_seconds),
         {:ok, max_samples} <-
           positive(Keyword.get(opts, :max_samples, CoreDefaults.get(:visibility, :max_samples)), :max_samples),
         {:ok, start} <- Time.epoch_to_j2000_seconds_fractional(t0),
         {:ok, finish} <- Time.epoch_to_j2000_seconds_fractional(t1) do
      {:ok, %{start_j2000_s: start, end_j2000_s: finish, step_seconds: step_seconds, max_samples: max_samples}}
    end
  end

  defp positive(value, _key) when is_integer(value) and value > 0 and value <= 0xFFFF_FFFF_FFFF_FFFF, do: {:ok, value}
  defp positive(_value, key), do: {:error, {:invalid_option, key}}

  defp sample_epoch(t0, step_index, step_seconds) do
    NaiveDateTime.add(t0, step_index * step_seconds, :second)
  end
end

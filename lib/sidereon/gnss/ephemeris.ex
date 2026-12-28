defmodule Sidereon.GNSS.Ephemeris do
  @moduledoc """
  A unified satellite-ephemeris sampling surface over every ephemeris source.

  `sample/4` evaluates a list of satellites across an epoch range at a fixed step
  and returns a tidy per-satellite, per-epoch table of ECEF position and satellite
  clock bias. The call is **identical** for every
  `t:Sidereon.GNSS.EphemerisSource.t/0`: a precise SP3 product, broadcast navigation
  messages, these with SSR or SBAS corrections, precise samples, an interpolant or a
  function of the caller.

  The grid sampler delegates to the core `ephemeris::sample` API. The underlying
  products are parsed once into resource handles and reused across every cell; no
  file is re-read per epoch. A function of the caller runs in the calling process.

  The broadcast models follow IS-GPS-200 (GPS LNAV), the Galileo OS-SIS-ICD, and
  the BeiDou BDS-SIS-ICD; precise products are SP3-c / SP3-d (IGS).

  ## Frame, time, and sign conventions

    * **Frame:** position is ITRF/IGS-realization ECEF, in meters
      (`x_m`, `y_m`, `z_m`), the same frame both products evaluate in.
    * **Time:** every epoch is in the time scale of the source, which is **GPS time
      (GPST)** for broadcast messages and for most precise products. No
      leap-second shifting is applied to the supplied epochs; the broadcast
      evaluator maps GPST onto each system's own scale (BDT for BeiDou,
      UTC-referenced for GLONASS) internally.
    * **Clock sign:** `clock_s` is the satellite clock offset in seconds, with a
      **positive value meaning the satellite clock is ahead of system time**. The
      pseudorange geometric correction is therefore `range + c * clock_s`. The SP3
      and broadcast paths share this convention (the broadcast value is the
      clock-polynomial total including the relativistic eccentricity term and the
      broadcast group delay).

  ## Gaps are explicit

  A cell whose satellite has no valid ephemeris at its epoch carries
  `status: :no_ephemeris` and `nil` position/clock fields. A precise source has none
  outside the records of the satellite, both ends included, unless
  `extrapolate: true` is stated. Broadcast epochs outside all records' fit intervals are
  gaps.

  ## Example

      {:ok, sp3} = Sidereon.GNSS.SP3.load("igs.sp3")

      rows =
        Sidereon.GNSS.Ephemeris.sample(sp3, ["G01", "E11"], %{
          from: ~N[2020-06-25 00:00:00],
          to: ~N[2020-06-25 01:00:00],
          step_s: 300
        })

      [%Sidereon.GNSS.Ephemeris.Row{} = row | _] = rows
      row.satellite_id   # "G01"
      row.status         # :ok | :no_ephemeris
      row.x_m            # ITRF/IGS ECEF X, meters (nil on a gap)
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Core.Types
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.Time
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.NifCallback

  require Sidereon.NifCallback

  defmodule Row do
    @moduledoc """
    One sampled satellite state at one epoch in the unified ephemeris table.

    `satellite_id` is the canonical RINEX token (e.g. `"G01"`); `epoch` is the
    `NaiveDateTime` the cell was evaluated at, in the time scale of the source. When `status` is `:ok`,
    `x_m`/`y_m`/`z_m` are the ITRF/IGS ECEF position in meters and `clock_s` is the
    satellite clock offset in seconds (positive = satellite clock ahead of system
    time, see `Sidereon.GNSS.Ephemeris`). When `status` is `:no_ephemeris` the source
    had no valid ephemeris at that epoch and the four value fields are `nil`.
    """
    @enforce_keys [:satellite_id, :epoch, :status, :x_m, :y_m, :z_m, :clock_s]
    defstruct [:satellite_id, :epoch, :status, :x_m, :y_m, :z_m, :clock_s]

    @type t :: %__MODULE__{
            satellite_id: String.t(),
            epoch: NaiveDateTime.t(),
            status: :ok | :no_ephemeris,
            x_m: float() | nil,
            y_m: float() | nil,
            z_m: float() | nil,
            clock_s: float() | nil
          }
  end

  @typedoc """
  The sampling window: a `from`/`to` epoch pair, both included, and a positive `step_s`
  in seconds. A last step that would end after `to` ends at `to`.
  """
  @type window :: %{
          required(:from) => NaiveDateTime.t(),
          required(:to) => NaiveDateTime.t(),
          required(:step_s) => number()
        }

  @typedoc "Any ephemeris source."
  @type source :: EphemerisSource.t()

  @doc """
  Sample `sat_ids` across the `window` from any ephemeris source.

  `sat_ids` is a list of canonical RINEX tokens (`"G01"`, `"E11"`, `"C06"`, `"R07"`).
  `window` is a map with `:from`, `:to` (`NaiveDateTime` in the time scale of the
  source), and `:step_s` (a positive number of seconds).

  Returns a flat list of `Sidereon.GNSS.Ephemeris.Row` structs, one per
  satellite-epoch cell, in `sat_ids` order then ascending epoch. A cell with no
  valid ephemeris carries `status: :no_ephemeris` and `nil` values; the handle is
  reused for every cell, so no file is re-read. A source or a satellite that is refused
  is `{:error, reason}`.

  Raises `ArgumentError` for a non-positive step or a window with `to` before
  `from`.

  ## Options

    * `:extrapolate` - evaluate epochs outside the records that a precise source has of a
      satellite, up to 900 s, with errors of up to decimetres. Default `false`: they are
      gaps.
    * `:max_rows` - the most rows that the table may have, one for each satellite and
      epoch. Its default fills 64 GiB of memory. A larger table is
      `{:error, :too_many_samples}` before the source is read.
  """
  @spec sample(source(), [String.t()], window(), keyword()) :: [Row.t()] | {:error, term()}
  @option_keys [:extrapolate, :max_rows]
  def sample(source, sat_ids, window, opts \\ [])

  def sample(source, sat_ids, %{from: from, to: to, step_s: step_s}, opts)
      when is_list(sat_ids) and is_number(step_s) and step_s > 0 do
    if NaiveDateTime.before?(to, from) do
      raise ArgumentError, "window `to` (#{to}) precedes `from` (#{from})"
    end

    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, satellites} <- satellites(sat_ids),
         {:ok, extrapolate?} <- CoreDefaults.extrapolate(opts),
         {:ok, max_rows} <- max_rows(Keyword.get(opts, :max_rows, CoreDefaults.get(:ephemeris_sample, :max_rows))),
         {:ok, start_s} <- Time.epoch_to_j2000_seconds_fractional(from),
         {:ok, stop_s} <- Time.epoch_to_j2000_seconds_fractional(to),
         grid = %{start_j2000_s: start_s, stop_j2000_s: stop_s, step_s: step_s / 1.0, max_rows: max_rows},
         {:ok, rows} <- NifCallback.call(NIF.ephemeris_source_sample(source, satellites, grid, extrapolate?)) do
      Enum.map(rows, &decode_row(&1, from, start_s))
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ephemeris_source_sample)
  end

  def sample(_source, _sat_ids, %{step_s: step_s}, _opts) do
    raise ArgumentError, "step_s must be a positive number, got: #{inspect(step_s)}"
  end

  defp max_rows(rows) when is_integer(rows) and rows > 0 and rows <= 0xFFFF_FFFF_FFFF_FFFF, do: {:ok, rows}
  defp max_rows(_rows), do: {:error, {:invalid_option, :max_rows}}

  defp satellites(sat_ids) do
    Enum.reduce_while(Enum.reverse(sat_ids), {:ok, []}, fn sat_id, {:ok, satellites} ->
      case Types.parse_sat_id(sat_id) do
        {:ok, letter, prn} -> {:cont, {:ok, [{letter, prn} | satellites]}}
        error -> {:halt, error}
      end
    end)
  end

  defp decode_row({satellite_id, epoch_j2000_s, position, clock_s}, from, start_s) do
    {x, y, z} = position || {nil, nil, nil}

    %Row{
      satellite_id: satellite_id,
      epoch: row_epoch(epoch_j2000_s, from, start_s),
      status: if(position, do: :ok, else: :no_ephemeris),
      x_m: x,
      y_m: y,
      z_m: z,
      clock_s: clock_s
    }
  end

  defp row_epoch(epoch_j2000_s, from, start_s) do
    offset_us = round((epoch_j2000_s - start_s) * 1_000_000)
    epoch = NaiveDateTime.add(from, offset_us, :microsecond)

    if rem(offset_us, 1_000_000) == 0 and elem(from.microsecond, 0) == 0 do
      NaiveDateTime.truncate(epoch, :second)
    else
      epoch
    end
  end
end

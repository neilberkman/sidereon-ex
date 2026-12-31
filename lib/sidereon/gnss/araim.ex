defmodule Sidereon.GNSS.ARAIM do
  @moduledoc """
  ARAIM snapshot integrity protection levels.

  This module binds the core ARAIM multi-hypothesis snapshot solver. Callers
  provide receiver geometry and integrity support message records. Returned HPL,
  VPL, EMT, and accuracy sigmas are meters.

  Results are exact for the given numbers and rounded once: the levels of
  `:conservative` and `:maast_automatic` up, all other numbers to the nearest
  double. See `araim/3` for input limits and times.
  """

  alias __MODULE__.{
    AraimAlgorithm,
    AraimDetailedResult,
    ConstellationIsm,
    FaultMode,
    FaultModeStatus,
    Geometry,
    IntegrityAllocation,
    Ism,
    Result,
    Row,
    SatelliteIsm
  }

  alias Sidereon.GNSS.ARAIM
  alias Sidereon.GNSS.Core.Types
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.Positioning.Solution
  alias Sidereon.NIF
  alias Sidereon.NifCall

  defmodule Row do
    @moduledoc """
    One satellite row in an ARAIM geometry snapshot.

    `:line_of_sight` is an ECEF receiver-to-satellite unit vector, and
    `:elevation_rad` is the receiver elevation angle in radians.
    """

    @enforce_keys [:id, :line_of_sight, :system, :elevation_rad]
    defstruct [:id, :line_of_sight, :system, :elevation_rad]

    @type t :: %__MODULE__{
            id: String.t(),
            line_of_sight: {float(), float(), float()} | [float()] | map(),
            system: String.t(),
            elevation_rad: float()
          }

    @doc """
    Build a satellite geometry row.

    `line_of_sight` is dimensionless ECEF `{e_x, e_y, e_z}` and
    `elevation_rad` is radians. If `system` is omitted, it is derived from the
    satellite token's leading letter.
    """
    @spec new(String.t(), {number(), number(), number()} | [number()] | map(), number(), atom() | String.t() | nil) ::
            t()
    def new(id, line_of_sight, elevation_rad, system \\ nil) do
      %__MODULE__{
        id: id,
        line_of_sight: line_of_sight,
        system: system || String.first(id),
        elevation_rad: elevation_rad / 1.0
      }
    end

    @doc """
    Build a row from receiver-relative azimuth and elevation in degrees.

    Azimuth is clockwise from north, elevation is above the local horizon, and
    `receiver` is `{lat_rad, lon_rad, height_m}`. Returns `{:error, :invalid_input}`
    for an elevation outside -90 to 90 degrees, a receiver latitude outside -pi/2 to
    pi/2 or a receiver longitude outside -pi to pi.
    """
    @spec from_az_el_deg(String.t(), number(), number(), ARAIM.Geometry.receiver(), atom() | String.t() | nil) ::
            {:ok, t()} | {:error, term()}
    def from_az_el_deg(id, azimuth_deg, elevation_deg, receiver, system \\ nil) do
      case NIF.araim_line_of_sight_from_az_el_deg(azimuth_deg / 1.0, elevation_deg / 1.0, receiver) do
        {e_x, e_y, e_z} ->
          {:ok, new(id, {e_x, e_y, e_z}, elevation_deg * :math.pi() / 180.0, system)}

        {:error, _} = err ->
          err
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :araim_line_of_sight_from_az_el_deg)
    end

    @doc false
    @spec to_nif_tuple(t()) :: {:ok, tuple()} | {:error, term()}
    def to_nif_tuple(%__MODULE__{id: id, line_of_sight: los, system: system, elevation_rad: elevation_rad}) do
      with {:ok, {e_x, e_y, e_z}} <- normalize_los(los),
           {:ok, system} <- ARAIM.system_letter(system) do
        {:ok, {id, {e_x, e_y, e_z}, system, elevation_rad / 1.0}}
      end
    end

    defp normalize_los([x, y, z]) when is_number(x) and is_number(y) and is_number(z),
      do: {:ok, {x / 1.0, y / 1.0, z / 1.0}}

    defp normalize_los(value) do
      case Types.normalize_ecef(value, :bad_line_of_sight) do
        {:ok, _} = ok -> ok
        {:error, :bad_line_of_sight} -> {:error, {:bad_line_of_sight, :expected_ecef_triplet}}
      end
    end
  end

  defmodule Geometry do
    @moduledoc """
    ARAIM snapshot geometry.

    `:receiver` is `{lat_rad, lon_rad, height_m}`. `:clock_systems` is the
    ordered receiver-clock column list, encoded as GNSS system letters.
    """

    alias Sidereon.GNSS.ARAIM.Row
    alias Sidereon.GNSS.Time
    alias Sidereon.NifCallback

    require NifCallback

    @enforce_keys [:rows, :receiver, :clock_systems]
    defstruct [:rows, :receiver, :clock_systems]

    @type receiver :: {float(), float(), float()}
    @type t :: %__MODULE__{
            rows: [Row.t()],
            receiver: receiver(),
            clock_systems: [String.t()]
          }

    @doc """
    Build an ARAIM geometry snapshot.

    Receiver latitude and longitude are radians, receiver height is meters, and
    clock systems use GNSS letters or supported atoms such as `:gps`.
    """
    @spec new([Row.t()], {number(), number(), number()}, [atom() | String.t()]) :: t()
    def new(rows, {lat_rad, lon_rad, height_m}, clock_systems) when is_list(rows) and is_list(clock_systems) do
      %__MODULE__{
        rows: rows,
        receiver: {lat_rad / 1.0, lon_rad / 1.0, height_m / 1.0},
        clock_systems: clock_systems
      }
    end

    @typedoc "A row as `{id, azimuth_deg, elevation_deg}`, `{id, azimuth_deg, elevation_deg, system}`, or a map."
    @type az_el_row ::
            {String.t(), number(), number()}
            | {String.t(), number(), number(), atom() | String.t()}
            | %{
                required(:id) => String.t(),
                required(:azimuth_deg) => number(),
                required(:elevation_deg) => number(),
                optional(:system) => atom() | String.t()
              }

    @doc """
    Build ARAIM geometry from per-satellite azimuth and elevation rows.

    Rows may be `{id, azimuth_deg, elevation_deg}`,
    `{id, azimuth_deg, elevation_deg, system}`, or maps with `:id`,
    `:azimuth_deg`, `:elevation_deg`, and optional `:system`. Angles and `receiver`
    have the ranges of `Sidereon.GNSS.ARAIM.Row.from_az_el_deg/5`, and a value outside
    them returns `{:error, :invalid_input}`.
    """
    @spec from_az_el_deg([az_el_row()], {number(), number(), number()}, [atom() | String.t()]) ::
            {:ok, t()} | {:error, term()}
    def from_az_el_deg(rows, receiver, clock_systems) when is_list(rows) and is_list(clock_systems) do
      receiver = normalize_receiver(receiver)

      rows
      |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
        with {:ok, {id, azimuth_deg, elevation_deg, system}} <- normalize_az_el_row(row),
             {:ok, geometry_row} <- Row.from_az_el_deg(id, azimuth_deg, elevation_deg, receiver, system) do
          {:cont, {:ok, [geometry_row | acc]}}
        else
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, geometry_rows} -> {:ok, new(Enum.reverse(geometry_rows), receiver, clock_systems)}
        {:error, _} = err -> err
      end
    end

    @doc """
    Build ARAIM geometry from a position solution.

    The rows are the satellites that `solution` used, in its order, seen from its position,
    and the clock systems are those it solved a clock for. `source` is any ephemeris source,
    `t:Sidereon.GNSS.EphemerisSource.t/0`, as a rule that of the solve; it places the
    satellites at `epoch`, the time of reception, a `NaiveDateTime` in the time scale of the
    source.

    Returns `{:error, :insufficient_geometry}` where the source has no state of a satellite at
    `epoch` or the satellites are fewer than the unknowns.
    """
    @spec from_solution(Solution.t(), EphemerisSource.t(), NaiveDateTime.t()) :: {:ok, t()} | {:error, term()}
    def from_solution(%Solution{} = solution, source, %NaiveDateTime{} = epoch) do
      %{x_m: x, y_m: y, z_m: z} = solution.position

      receiver =
        case solution.geodetic do
          %{lat_rad: lat_rad, lon_rad: lon_rad, height_m: height_m} -> {lat_rad, lon_rad, height_m}
          nil -> nil
        end

      with {:ok, term} <- EphemerisSource.to_nif_term(source),
           {:ok, t_j2000_s} <- Time.epoch_to_j2000_seconds_fractional(epoch),
           systems = solution.metadata.systems,
           {:ok, {rows, receiver}} <-
             NifCallback.call(
               NIF.araim_geometry_from_solution(term, {x, y, z}, receiver, systems, solution.used_sats, t_j2000_s)
             ) do
        rows =
          Enum.map(rows, fn {id, line_of_sight, system, elevation_rad} ->
            Row.new(id, line_of_sight, elevation_rad, system)
          end)

        {:ok, new(rows, receiver, systems)}
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :araim_geometry_from_solution)
    end

    def from_solution(%Solution{}, _source, _epoch), do: {:error, {:invalid_field, :epoch}}
    def from_solution(_solution, _source, _epoch), do: {:error, {:invalid_field, :solution}}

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
        case Row.to_nif_tuple(row) do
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

    defp normalize_receiver({lat_rad, lon_rad, height_m}), do: {lat_rad / 1.0, lon_rad / 1.0, height_m / 1.0}

    defp normalize_az_el_row({id, azimuth_deg, elevation_deg}) do
      {:ok, {id, azimuth_deg, elevation_deg, nil}}
    end

    defp normalize_az_el_row({id, azimuth_deg, elevation_deg, system}) do
      {:ok, {id, azimuth_deg, elevation_deg, system}}
    end

    defp normalize_az_el_row(%{id: id, azimuth_deg: azimuth_deg, elevation_deg: elevation_deg} = row) do
      {:ok, {id, azimuth_deg, elevation_deg, Map.get(row, :system)}}
    end

    defp normalize_az_el_row(_row), do: {:error, :bad_araim_row}
  end

  defmodule SatelliteIsmModel do
    @moduledoc """
    Per-satellite integrity and accuracy model without a satellite identity.

    Sigmas and nominal bias are meters. Optional effective sigmas let callers
    pass already-computed local integrity and accuracy range sigmas. `:p_sat` is
    the prior satellite-fault probability.
    """

    use Sidereon.Validation.OptionKeys

    @enforce_keys [:sigma_ura_m, :sigma_ure_m, :b_nom_m, :p_sat]
    defstruct [:sigma_ura_m, :sigma_ure_m, :effective_sigma_int_m, :effective_sigma_acc_m, :b_nom_m, :p_sat]

    @type t :: %__MODULE__{
            sigma_ura_m: float(),
            sigma_ure_m: float(),
            effective_sigma_int_m: float() | nil,
            effective_sigma_acc_m: float() | nil,
            b_nom_m: float(),
            p_sat: float()
          }

    @doc """
    Build a per-satellite ISM model.

    Sigma and bias inputs are meters. `opts` may include
    `:effective_sigma_int_m` and `:effective_sigma_acc_m`; supply both or omit
    both.
    """
    @spec new(number(), number(), number(), number(), keyword()) :: t()
    @option_keys {[:effective_sigma_acc_m, :effective_sigma_int_m], raise: true}
    def new(sigma_ura_m, sigma_ure_m, b_nom_m, p_sat, opts \\ []) do
      %__MODULE__{
        sigma_ura_m: sigma_ura_m / 1.0,
        sigma_ure_m: sigma_ure_m / 1.0,
        effective_sigma_int_m: optional_float(Keyword.get(opts, :effective_sigma_int_m)),
        effective_sigma_acc_m: optional_float(Keyword.get(opts, :effective_sigma_acc_m)),
        b_nom_m: b_nom_m / 1.0,
        p_sat: p_sat / 1.0
      }
    end

    @doc """
    Construct the ADD v3.0 dual-frequency model at an elevation in radians.
    Unsupported systems return `{:error, {:unsupported_constellation, letter}}`.

    `{:error, :invalid_ism}` for range errors or a bias outside `[0, 1.0e30]` m, a `p_sat`
    that is neither 0 nor in `[1.0e-100, 1)`, and an elevation outside 5 to 90 degrees.
    """
    @spec add_v3_0(atom() | String.t(), number(), number(), number(), number(), number()) ::
            {:ok, t()} | {:error, term()}
    def add_v3_0(system, elevation_rad, ura, ure, bias, p_sat) do
      with {:ok, system} <- ARAIM.system_letter(system),
           {:ok, {ura, ure, int, acc, bias, p_sat}} <-
             Sidereon.NIF.araim_add_v3_0(system, elevation_rad / 1.0, ura / 1.0, ure / 1.0, bias / 1.0, p_sat / 1.0) do
        {:ok,
         %__MODULE__{
           sigma_ura_m: ura,
           sigma_ure_m: ure,
           effective_sigma_int_m: int,
           effective_sigma_acc_m: acc,
           b_nom_m: bias,
           p_sat: p_sat
         }}
      end
    end

    @doc false
    @spec to_nif_tuple(t()) :: tuple()
    def to_nif_tuple(%__MODULE__{} = model) do
      {
        model.sigma_ura_m,
        model.sigma_ure_m,
        model.effective_sigma_int_m,
        model.effective_sigma_acc_m,
        model.b_nom_m,
        model.p_sat
      }
    end

    defp optional_float(nil), do: nil
    defp optional_float(value), do: value / 1.0
  end

  defmodule ConstellationIsm do
    @moduledoc """
    Per-constellation ARAIM ISM defaults.

    `:p_const` is the constellation-wide fault prior. The default satellite
    model uses meters for sigma and bias fields.
    """

    alias Sidereon.GNSS.ARAIM.SatelliteIsmModel

    @enforce_keys [:system, :p_const, :default_sat]
    defstruct [:system, :p_const, :default_sat]

    @type t :: %__MODULE__{
            system: String.t(),
            p_const: float(),
            default_sat: SatelliteIsmModel.t()
          }

    @doc """
    Build a per-constellation ISM record.
    """
    @spec new(atom() | String.t(), number(), SatelliteIsmModel.t()) :: t()
    def new(system, p_const, %SatelliteIsmModel{} = default_sat) do
      %__MODULE__{system: system, p_const: p_const / 1.0, default_sat: default_sat}
    end

    @doc false
    @spec to_nif_tuple(t()) :: {:ok, tuple()} | {:error, term()}
    def to_nif_tuple(%__MODULE__{} = ism) do
      with {:ok, system} <- ARAIM.system_letter(ism.system) do
        {:ok, {system, ism.p_const, SatelliteIsmModel.to_nif_tuple(ism.default_sat)}}
      end
    end
  end

  defmodule SatelliteIsm do
    @moduledoc """
    Per-satellite ARAIM ISM override.

    Sigma and nominal-bias fields are meters. Optional effective sigmas let
    callers pass already-computed local integrity and accuracy range sigmas.
    `:p_sat` is the prior satellite-fault probability.
    """

    use Sidereon.Validation.OptionKeys

    @enforce_keys [:id, :sigma_ura_m, :sigma_ure_m, :b_nom_m, :p_sat]
    defstruct [:id, :sigma_ura_m, :sigma_ure_m, :effective_sigma_int_m, :effective_sigma_acc_m, :b_nom_m, :p_sat]

    @type t :: %__MODULE__{
            id: String.t(),
            sigma_ura_m: float(),
            sigma_ure_m: float(),
            effective_sigma_int_m: float() | nil,
            effective_sigma_acc_m: float() | nil,
            b_nom_m: float(),
            p_sat: float()
          }

    @doc """
    Build a satellite-specific ISM override.

    Sigma and bias inputs are meters. `opts` may include
    `:effective_sigma_int_m` and `:effective_sigma_acc_m`; supply both or omit
    both.
    """
    @spec new(String.t(), number(), number(), number(), number(), keyword()) :: t()
    @option_keys {[:effective_sigma_acc_m, :effective_sigma_int_m], raise: true}
    def new(id, sigma_ura_m, sigma_ure_m, b_nom_m, p_sat, opts \\ []) do
      %__MODULE__{
        id: id,
        sigma_ura_m: sigma_ura_m / 1.0,
        sigma_ure_m: sigma_ure_m / 1.0,
        effective_sigma_int_m: optional_float(Keyword.get(opts, :effective_sigma_int_m)),
        effective_sigma_acc_m: optional_float(Keyword.get(opts, :effective_sigma_acc_m)),
        b_nom_m: b_nom_m / 1.0,
        p_sat: p_sat / 1.0
      }
    end

    @doc false
    @spec to_nif_tuple(t()) :: tuple()
    def to_nif_tuple(%__MODULE__{} = ism) do
      {
        ism.id,
        ism.sigma_ura_m,
        ism.sigma_ure_m,
        ism.effective_sigma_int_m,
        ism.effective_sigma_acc_m,
        ism.b_nom_m,
        ism.p_sat
      }
    end

    defp optional_float(nil), do: nil
    defp optional_float(value), do: value / 1.0
  end

  defmodule Ism do
    @moduledoc """
    ARAIM integrity support message input.

    The message contains per-constellation defaults and optional per-satellite
    overrides.
    """

    alias Sidereon.GNSS.ARAIM.ConstellationIsm
    alias Sidereon.GNSS.ARAIM.SatelliteIsm

    @enforce_keys [:constellations, :satellites]
    defstruct [:constellations, :satellites]

    @type t :: %__MODULE__{
            constellations: [ConstellationIsm.t()],
            satellites: [SatelliteIsm.t()]
          }

    @doc """
    Build an ISM input.
    """
    @spec new([ConstellationIsm.t()], [SatelliteIsm.t()]) :: t()
    def new(constellations, satellites \\ []) when is_list(constellations) and is_list(satellites) do
      %__MODULE__{constellations: constellations, satellites: satellites}
    end

    @doc false
    @spec to_nif_terms(t()) :: {:ok, {[tuple()], [tuple()]}} | {:error, term()}
    def to_nif_terms(%__MODULE__{constellations: constellations, satellites: satellites}) do
      with {:ok, constellation_terms} <- constellations(constellations) do
        {:ok, {constellation_terms, Enum.map(satellites, &SatelliteIsm.to_nif_tuple/1)}}
      end
    end

    defp constellations(values) do
      values
      |> Enum.reduce_while({:ok, []}, fn value, {:ok, acc} ->
        case ConstellationIsm.to_nif_tuple(value) do
          {:ok, tuple} -> {:cont, {:ok, [tuple | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, tuples} -> {:ok, Enum.reverse(tuples)}
        {:error, _} = err -> err
      end
    end
  end

  defmodule IntegrityAllocation do
    @moduledoc """
    ARAIM integrity and continuity risk allocation.

    PHMI and false-alert fields are probabilities, `0.0` where allowed or in
    `[1.0e-100, 1.0)`; `Sidereon.GNSS.ARAIM.araim/3` lists where zero is allowed.
    Protection levels returned by the solver are meters.
    """

    @enforce_keys [
      :phmi_total,
      :phmi_vert,
      :phmi_hor,
      :pfa_vert,
      :pfa_hor,
      :p_threshold_unmonitored,
      :max_fault_order
    ]
    defstruct [
      :phmi_total,
      :phmi_vert,
      :phmi_hor,
      :pfa_vert,
      :pfa_hor,
      :p_threshold_unmonitored,
      :max_fault_order,
      :p_emt
    ]

    @type t :: %__MODULE__{
            phmi_total: float(),
            phmi_vert: float(),
            phmi_hor: float(),
            pfa_vert: float(),
            pfa_hor: float(),
            p_threshold_unmonitored: float(),
            p_emt: float() | nil,
            max_fault_order: non_neg_integer()
          }

    @doc """
    Return the core LPV-200 ARAIM allocation.
    """
    @spec lpv_200() :: t()
    def lpv_200 do
      from_nif_tuple(NIF.araim_lpv_200_allocation())
    end

    @doc false
    @spec to_nif_tuple(t()) :: tuple()
    def to_nif_tuple(%__MODULE__{} = allocation) do
      {
        allocation.phmi_total / 1.0,
        allocation.phmi_vert / 1.0,
        allocation.phmi_hor / 1.0,
        allocation.pfa_vert / 1.0,
        allocation.pfa_hor / 1.0,
        allocation.p_threshold_unmonitored / 1.0,
        {(allocation.p_emt || lpv_200().p_emt) / 1.0, allocation.max_fault_order}
      }
    end

    @doc false
    @spec from_nif_tuple(tuple()) :: t()
    def from_nif_tuple(
          {phmi_total, phmi_vert, phmi_hor, pfa_vert, pfa_hor, p_threshold_unmonitored, {p_emt, max_fault_order}}
        ) do
      %__MODULE__{
        phmi_total: phmi_total,
        phmi_vert: phmi_vert,
        phmi_hor: phmi_hor,
        pfa_vert: pfa_vert,
        pfa_hor: pfa_hor,
        p_threshold_unmonitored: p_threshold_unmonitored,
        p_emt: p_emt,
        max_fault_order: max_fault_order
      }
    end

    def from_nif_tuple(
          {phmi_total, phmi_vert, phmi_hor, pfa_vert, pfa_hor, p_threshold_unmonitored, p_emt, max_fault_order}
        ) do
      from_nif_tuple(
        {phmi_total, phmi_vert, phmi_hor, pfa_vert, pfa_hor, p_threshold_unmonitored, {p_emt, max_fault_order}}
      )
    end

    def from_nif_tuple({phmi_total, phmi_vert, phmi_hor, pfa_vert, pfa_hor, p_threshold_unmonitored, max_fault_order}) do
      from_nif_tuple(
        {phmi_total, phmi_vert, phmi_hor, pfa_vert, pfa_hor, p_threshold_unmonitored, {1.0e-5, max_fault_order}}
      )
    end
  end

  defmodule FaultMode do
    @moduledoc """
    Per-hypothesis ARAIM monitor data.

    Sigma, bias, and threshold vectors are local `{east_m, north_m, up_m}` in
    meters. `:monitorable` is false when the remaining satellites give no position:
    along some direction, the line-of-sight components of the satellites of each
    receiver clock deviate from their mean by at most `2^-46` (root sum of squares).
    The three vectors of such a mode are infinite, which a float cannot hold, and
    contain the largest double, `1.7976931348623157e308`, instead.
    """

    @enforce_keys [
      :excluded,
      :excluded_constellation,
      :prior,
      :sigma_int_enu_m,
      :bias_enu_m,
      :threshold_enu_m,
      :monitorable
    ]
    defstruct [
      :excluded,
      :excluded_constellation,
      :prior,
      :sigma_int_enu_m,
      :bias_enu_m,
      :threshold_enu_m,
      :monitorable
    ]

    @type t :: %__MODULE__{
            excluded: [String.t()],
            excluded_constellation: String.t() | nil,
            prior: float(),
            sigma_int_enu_m: {float(), float(), float()},
            bias_enu_m: {float(), float(), float()},
            threshold_enu_m: {float(), float(), float()},
            monitorable: boolean()
          }
  end

  defmodule Result do
    @moduledoc """
    ARAIM protection-level result.

    `:hpl_m`, `:vpl_m`, `:emt_m`, and sigma fields are meters. Positive-infinite
    HPL and VPL bounds are represented as `:infinity`; an unavailable result can
    contain finite or unbounded bounds. The bound of an axis whose integrity
    allocation is zero is `:infinity` in an available result too. `:available` is
    true when the protection-level solve met the supplied allocation.
    `:availability` is kept as an alias. `:p_unmonitored` is the probability of all
    fault modes that are not monitored: those not listed, those that leave no
    position, and those that the second pass removes.
    """

    alias Sidereon.GNSS.ARAIM.FaultMode

    @enforce_keys [
      :hpl_m,
      :vpl_m,
      :sigma_acc_h_m,
      :sigma_acc_v_m,
      :emt_m,
      :fault_modes,
      :p_unmonitored,
      :available,
      :availability
    ]
    defstruct [
      :hpl_m,
      :vpl_m,
      :sigma_acc_h_m,
      :sigma_acc_v_m,
      :emt_m,
      :fault_modes,
      :p_unmonitored,
      :available,
      :availability
    ]

    @type t :: %__MODULE__{
            hpl_m: float() | :infinity,
            vpl_m: float() | :infinity,
            sigma_acc_h_m: float(),
            sigma_acc_v_m: float(),
            emt_m: float(),
            fault_modes: [FaultMode.t()],
            p_unmonitored: float(),
            available: boolean(),
            availability: boolean()
          }
  end

  defmodule AraimAlgorithm do
    @moduledoc """
    ARAIM MHSS solver algorithm selection.

    - `:conservative` (default) selects the two-pass EU-US Working Group C
      Reference ADD v3.1 MHSS algorithm using the caller's `max_fault_order`.
      VPL is the smallest double at which the integrity equation holds, and HPL
      the exact root of the sum of squares of both horizontal levels, rounded up.
    - `:maast_automatic` selects the same two-pass ADD v3.1 MHSS algorithm with
      an automatic maximum fault order derived from the exact Poisson-binomial
      tail probability against `p_threshold_unmonitored` (WG-C Milestone 3
      Report Annex A). Levels are rounded as those of `:conservative`.
    - `:add_first_pass` selects the single-pass ADD v3.1 / v3.0 equations
      without second-pass double-counting removal. HPL and VPL are the exact
      levels rounded to the nearest double.
    """
    alias Sidereon.NIF

    @type t :: :conservative | :maast_automatic | :add_first_pass

    @doc "Return the core default ARAIM algorithm."
    @spec default() :: t()
    def default, do: NIF.araim_algorithm_default()
  end

  defmodule FaultModeStatus do
    @moduledoc """
    Per-mode disposition aligned with `Sidereon.GNSS.ARAIM.Result.fault_modes`.

    - `:monitored` - kept in the final protection levels and monitor threshold.
    - `:unmonitorable` - left out because the remaining satellites give no
      position; see `Sidereon.GNSS.ARAIM.FaultMode`.
    - `:removed_in_allocation` - gives a position, and was removed in the second
      pass.
    """
    @type t :: :monitored | :unmonitorable | :removed_in_allocation
  end

  defmodule AraimDetailedResult do
    @moduledoc "ARAIM protection-level result paired with per-mode status dispositions. This struct compares by value."

    alias Sidereon.GNSS.ARAIM.FaultModeStatus
    alias Sidereon.GNSS.ARAIM.Result

    @enforce_keys [:result, :mode_statuses]
    defstruct [:result, :mode_statuses]

    @type t :: %__MODULE__{
            result: Result.t(),
            mode_statuses: [FaultModeStatus.t()]
          }
  end

  @type araim_error ::
          :insufficient_geometry
          | :unmonitorable_fault_mass
          | :numerical_failure
          | :invalid_ism
          | :invalid_allocation
          | :invalid_algorithm
          | term()

  @doc """
  Run ARAIM for a geometry snapshot, ISM input, and integrity allocation.

  Uses the default `:conservative` two-pass EU-US Working Group C Reference ADD
  v3.1 MHSS algorithm with the allocation's `max_fault_order`.

  Returned HPL, VPL, EMT, and accuracy sigma values are meters. Positive-infinite
  HPL and VPL bounds are represented as `:infinity`; unavailable results can
  also contain finite bounds.

  The given numbers are taken as exact, and every result is the exact one rounded
  once: HPL and VPL up, all other numbers to the nearest double. Two jumps of the
  risk whose separations and biases both differ, or the risk and its target, count
  as equal if they agree to 3000 bits.

  ## Time and memory

  Both grow with the number of fault modes: tens of microseconds for ten
  satellites, about 1 s and 0.1 GB for 150,000 modes, and up to 4 kB for each mode
  in lists of millions. A level at the jump of a fault mode, or satellites placed
  symmetrically, can take up to about 50 ms with a few modes, and line-of-sight
  components or nominal biases that are not zero but below `1.0e-120` up to 0.5 s.
  A list of fault modes that no memory can be reserved for returns
  `{:error, :numerical_failure}`. A system that promises more memory than it has can
  still end the VM.

  ## Input limits

    * Effective integrity and accuracy range sigmas must lie in `[1.0e-30, 1.0e30]` m
      (`sigma_ura_m <= 1.0e30` m), with the largest-to-smallest integrity sigma
      ratio and largest-to-smallest accuracy sigma ratio across the geometry each
      at most `1.0e15`, nominal biases `b_nom_m` in `[0.0, 1.0e30]` m, and fault
      probabilities (`p_sat`, `p_const`) equal to `0.0` or in `[1.0e-100, 1.0)`.
      Inputs outside these bounds, and an accuracy sigma above the integrity sigma
      of the same satellite, return `{:error, :invalid_ism}`.
    * Integrity and continuity budgets (`phmi_total`, `phmi_vert`, `phmi_hor`,
      `pfa_vert`, `pfa_hor`, `p_threshold_unmonitored`, `p_emt`) must be `0.0`
      where allowed (disabled axis, zero unmonitored or EMT threshold, or zero
      `pfa_vert` / `pfa_hor` on an active axis when no fault modes are monitored)
      or in `[1.0e-100, 1.0)`, with `phmi_total > 0.0` and at least one of
      `phmi_vert` or `phmi_hor` strictly positive (both zero is refused).
      Inputs outside these bounds return `{:error, :invalid_allocation}`.
  """
  @spec araim(Geometry.t(), Ism.t(), IntegrityAllocation.t()) :: {:ok, Result.t()} | {:error, araim_error()}
  def araim(%Geometry{} = geometry, %Ism{} = ism, %IntegrityAllocation{} = allocation) do
    with {:ok, {rows, receiver, clock_systems}} <- Geometry.to_nif_terms(geometry),
         {:ok, {constellations, satellites}} <- Ism.to_nif_terms(ism) do
      case NIF.araim_solve(
             rows,
             receiver,
             clock_systems,
             constellations,
             satellites,
             IntegrityAllocation.to_nif_tuple(allocation)
           ) do
        {:ok, result} -> {:ok, result(result)}
        {:error, _} = err -> err
        other -> {:error, other}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :araim_solve)
  end

  @doc """
  Run ARAIM for a geometry snapshot, ISM input, integrity allocation, and explicit algorithm.

  Enforces the same ISM and allocation input limits as `araim/3` (returning
  `{:error, :invalid_ism}` or `{:error, :invalid_allocation}` outside range)
  and `{:error, :invalid_algorithm}` for an unknown algorithm atom.
  """
  @spec araim_with_algorithm(Geometry.t(), Ism.t(), IntegrityAllocation.t(), AraimAlgorithm.t()) ::
          {:ok, Result.t()} | {:error, araim_error()}
  def araim_with_algorithm(%Geometry{} = geometry, %Ism{} = ism, %IntegrityAllocation{} = allocation, algorithm) do
    with {:ok, {rows, receiver, clock_systems}} <- Geometry.to_nif_terms(geometry),
         {:ok, {constellations, satellites}} <- Ism.to_nif_terms(ism) do
      case NIF.araim_solve_with_algorithm(
             rows,
             receiver,
             clock_systems,
             constellations,
             satellites,
             IntegrityAllocation.to_nif_tuple(allocation),
             algorithm
           ) do
        {:ok, result} -> {:ok, result(result)}
        {:error, _} = err -> err
        other -> {:error, other}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :araim_solve_with_algorithm)
  end

  @doc """
  Run ARAIM with an explicit algorithm and return both the protection-level result
  and the per-mode disposition list aligned with `result.fault_modes`.

  Enforces the same ISM and allocation input limits as `araim/3` (returning
  `{:error, :invalid_ism}` or `{:error, :invalid_allocation}` outside range)
  and `{:error, :invalid_algorithm}` for an unknown algorithm atom.
  """
  @spec araim_detailed(Geometry.t(), Ism.t(), IntegrityAllocation.t(), AraimAlgorithm.t()) ::
          {:ok, AraimDetailedResult.t()} | {:error, araim_error()}
  def araim_detailed(%Geometry{} = geometry, %Ism{} = ism, %IntegrityAllocation{} = allocation, algorithm) do
    with {:ok, {rows, receiver, clock_systems}} <- Geometry.to_nif_terms(geometry),
         {:ok, {constellations, satellites}} <- Ism.to_nif_terms(ism) do
      case NIF.araim_solve_detailed(
             rows,
             receiver,
             clock_systems,
             constellations,
             satellites,
             IntegrityAllocation.to_nif_tuple(allocation),
             algorithm
           ) do
        {:ok, %{result: fields, mode_statuses: mode_statuses}} ->
          {:ok, %AraimDetailedResult{result: result(fields), mode_statuses: mode_statuses}}

        {:error, _} = err ->
          err

        other ->
          {:error, other}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :araim_solve_detailed)
  end

  @doc """
  List the fault modes that ARAIM considers for a geometry, without computing levels.

  Each mode is `%{excluded: [satellite], excluded_constellation: system | nil, prior: p}`, with
  the probability of the fault before any observation. The mode without a fault comes first.
  Fault events are added until the mass that is left out is at most
  `p_threshold_unmonitored` or `max_fault_order` is reached. The modes of single satellites
  whose joint probability is at most a hundredth of that of their constellation are part of
  the mode of the constellation.

  The input limits are those of `araim/3`.
  """
  @spec fault_modes(Geometry.t(), Ism.t(), IntegrityAllocation.t()) ::
          {:ok, [%{excluded: [String.t()], excluded_constellation: String.t() | nil, prior: float()}]}
          | {:error, araim_error()}
  def fault_modes(%Geometry{} = geometry, %Ism{} = ism, %IntegrityAllocation{} = allocation) do
    with {:ok, {rows, receiver, clock_systems}} <- Geometry.to_nif_terms(geometry),
         {:ok, {constellations, satellites}} <- Ism.to_nif_terms(ism),
         {:ok, modes} <-
           NIF.araim_fault_modes(
             rows,
             receiver,
             clock_systems,
             constellations,
             satellites,
             IntegrityAllocation.to_nif_tuple(allocation)
           ) do
      {:ok,
       Enum.map(modes, fn {excluded, constellation, prior} ->
         %{excluded: excluded, excluded_constellation: constellation, prior: prior}
       end)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :araim_fault_modes)
  end

  @doc false
  @spec system_letter(atom() | String.t()) :: {:ok, String.t()} | {:error, term()}
  def system_letter(system) when is_atom(system) do
    case Sidereon.GNSS.System.letter(system) do
      {:ok, letter} -> {:ok, letter}
      _ -> {:error, :bad_system}
    end
  end

  def system_letter(<<letter::binary-size(1)>>) do
    {:ok, String.upcase(letter)}
  end

  def system_letter(_other), do: {:error, :bad_system}

  defp result(fields) do
    %Result{
      hpl_m: fields.hpl_m,
      vpl_m: fields.vpl_m,
      sigma_acc_h_m: fields.sigma_acc_h_m,
      sigma_acc_v_m: fields.sigma_acc_v_m,
      emt_m: fields.emt_m,
      fault_modes: Enum.map(fields.fault_modes, &fault_mode/1),
      p_unmonitored: fields.p_unmonitored,
      available: fields.available,
      availability: fields.available
    }
  end

  defp fault_mode(fields) do
    %FaultMode{
      excluded: fields.excluded,
      excluded_constellation: fields.excluded_constellation,
      prior: fields.prior,
      sigma_int_enu_m: fields.sigma_int_enu_m,
      bias_enu_m: fields.bias_enu_m,
      threshold_enu_m: fields.threshold_enu_m,
      monitorable: fields.monitorable
    }
  end
end

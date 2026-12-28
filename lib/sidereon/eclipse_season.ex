defmodule Sidereon.EclipseSeason do
  @moduledoc """
  Eclipse seasons of Earth orbits and GNSS yaw-turn seasons.

  Computes orbit shadow-season spans, per-revolution penumbra and umbra
  crossings, instantaneous shadow clearances, GNSS attitude-law beta limits, and
  serial or parallel constellation season batches over
  `Sidereon.GNSS.Attitude.OrbitAttitudeTrajectory`.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.GNSS.Attitude.AttitudeMode
  alias Sidereon.GNSS.Attitude.AttitudeSample
  alias Sidereon.GNSS.Attitude.GnssAttitudeError
  alias Sidereon.GNSS.Attitude.GnssAttitudeLaw
  alias Sidereon.GNSS.Attitude.OrbitAttitudeTrajectory
  alias Sidereon.NIF
  alias Sidereon.Validation.OptionKeys

  @season_geometry_keys [:limit, :earth, :scan_step_s, :time_tolerance_s, :shadow_passes, :gm_m3_s2]

  @type limit :: :penumbra | :umbra | {:beta, float()}
  @type earth_model :: :spherical | :wgs84_oblate
  @type beta_limit ::
          {:fixed, float()}
          | {:yaw_rate, float()}
          | {:hysteresis, %{enter_rad: float(), exit_rad: float()}}

  defmodule SeasonOptions do
    @moduledoc "Controls for eclipse-season and yaw-turn season searches."

    alias Sidereon.EclipseSeason
    alias Sidereon.NIF

    @enforce_keys [:limit, :earth, :time_tolerance_s, :shadow_passes, :gm_m3_s2]
    defstruct [:limit, :earth, :scan_step_s, :time_tolerance_s, :shadow_passes, :gm_m3_s2]

    @type t :: %__MODULE__{
            limit: EclipseSeason.limit(),
            earth: EclipseSeason.earth_model(),
            scan_step_s: float() | nil,
            time_tolerance_s: float(),
            shadow_passes: boolean(),
            gm_m3_s2: float()
          }

    @doc "Return the core default `SeasonOptions`."
    @spec default() :: t()
    def default, do: struct!(__MODULE__, NIF.eclipse_season_options_default())
  end

  defmodule SeasonSpan do
    @moduledoc "A span of time in which `|beta|` stays below a season limit."

    @enforce_keys [
      :entry_s,
      :exit_s,
      :entry_in_window,
      :exit_in_window,
      :entry_beta_rad,
      :exit_beta_rad,
      :min_abs_beta_rad,
      :min_abs_beta_epoch_s
    ]
    defstruct [
      :entry_s,
      :exit_s,
      :entry_in_window,
      :exit_in_window,
      :entry_beta_rad,
      :exit_beta_rad,
      :min_abs_beta_rad,
      :min_abs_beta_epoch_s
    ]

    @type t :: %__MODULE__{
            entry_s: float(),
            exit_s: float(),
            entry_in_window: boolean(),
            exit_in_window: boolean(),
            entry_beta_rad: float(),
            exit_beta_rad: float(),
            min_abs_beta_rad: float(),
            min_abs_beta_epoch_s: float()
          }

    @doc "Length of the span (`exit_s - entry_s`) in seconds."
    @spec duration_s(t()) :: float()
    def duration_s(%__MODULE__{entry_s: entry_s, exit_s: exit_s}), do: exit_s - entry_s
  end

  defmodule ShadowPass do
    @moduledoc "One crossing of the Earth's shadow."

    @enforce_keys [
      :penumbra_entry_s,
      :penumbra_exit_s,
      :deepest_s,
      :beta_rad,
      :duration_s,
      :umbra_duration_s
    ]
    defstruct [
      :penumbra_entry_s,
      :penumbra_exit_s,
      :umbra_entry_s,
      :umbra_exit_s,
      :deepest_s,
      :beta_rad,
      :duration_s,
      :umbra_duration_s
    ]

    @type t :: %__MODULE__{
            penumbra_entry_s: float(),
            penumbra_exit_s: float(),
            umbra_entry_s: float() | nil,
            umbra_exit_s: float() | nil,
            deepest_s: float(),
            beta_rad: float(),
            duration_s: float(),
            umbra_duration_s: float()
          }
  end

  defmodule EclipseSeason do
    @moduledoc "An eclipse season with its span and per-revolution shadow crossings."

    @enforce_keys [:span, :passes]
    defstruct [:span, :passes]

    @type t :: %__MODULE__{
            span: SeasonSpan.t(),
            passes: [ShadowPass.t()]
          }

    @doc "Return the crossing with the longest penumbra duration, or `nil` when `passes` is empty."
    @spec longest_pass(t()) :: ShadowPass.t() | nil
    def longest_pass(%__MODULE__{passes: []}), do: nil

    def longest_pass(%__MODULE__{passes: [first | rest]}) do
      Enum.reduce(rest, first, fn pass, best ->
        if total_cmp_key(pass.duration_s) >= total_cmp_key(best.duration_s), do: pass, else: best
      end)
    end

    defp total_cmp_key(value) when is_integer(value), do: total_cmp_key(value / 1.0)

    defp total_cmp_key(value) when is_float(value) do
      <<bits::signed-64>> = <<value::float-64>>
      if bits < 0, do: Bitwise.bxor(bits, 0x7FFF_FFFF_FFFF_FFFF), else: bits
    end
  end

  defmodule SeasonGeometry do
    @moduledoc "Instantaneous beta angle, switching functions, clearances, and osculating orbit rates."

    @enforce_keys [
      :beta_rad,
      :penumbra_function_rad,
      :umbra_function_rad,
      :penumbra_clearance_rad,
      :umbra_clearance_rad,
      :eccentricity,
      :period_s
    ]
    defstruct [
      :beta_rad,
      :penumbra_function_rad,
      :umbra_function_rad,
      :penumbra_clearance_rad,
      :umbra_clearance_rad,
      :eccentricity,
      :period_s,
      :noon_rate_rad_s,
      :midnight_rate_rad_s
    ]

    @type t :: %__MODULE__{
            beta_rad: float(),
            penumbra_function_rad: float(),
            umbra_function_rad: float(),
            penumbra_clearance_rad: float(),
            umbra_clearance_rad: float(),
            eccentricity: float(),
            period_s: float(),
            noon_rate_rad_s: float() | nil,
            midnight_rate_rad_s: float() | nil
          }
  end

  defmodule TurnLimit do
    @moduledoc "One departure of a GNSS attitude law from nominal yaw steering and its beta limit."

    alias Sidereon.EclipseSeason

    @enforce_keys [:mode, :limit]
    defstruct [:mode, :limit]

    @type t :: %__MODULE__{
            mode: AttitudeMode.t(),
            limit: EclipseSeason.beta_limit()
          }
  end

  defmodule GnssTurnLimits do
    @moduledoc "Beta limits at which a GNSS attitude law departs from nominal yaw steering."

    defstruct [:noon, :midnight, :low_beta]

    @type t :: %__MODULE__{
            noon: TurnLimit.t() | nil,
            midnight: TurnLimit.t() | nil,
            low_beta: TurnLimit.t() | nil
          }
  end

  defmodule YawTurnSeason do
    @moduledoc "A span in which a GNSS attitude law departs from nominal yaw steering on each revolution."

    alias Sidereon.EclipseSeason

    @enforce_keys [:mode, :limit, :span]
    defstruct [:mode, :limit, :span]

    @type t :: %__MODULE__{
            mode: AttitudeMode.t(),
            limit: EclipseSeason.beta_limit(),
            span: SeasonSpan.t()
          }
  end

  defmodule GnssTurnSeasons do
    @moduledoc "Noon, midnight/shadow, and low-beta yaw-turn seasons of a GNSS satellite."

    defstruct noon: [], midnight: [], low_beta: []

    @type t :: %__MODULE__{
            noon: [YawTurnSeason.t()],
            midnight: [YawTurnSeason.t()],
            low_beta: [YawTurnSeason.t()]
          }
  end

  defmodule SatelliteSeasons do
    @moduledoc "Eclipse seasons and yaw-turn seasons for one satellite of a constellation."

    @enforce_keys [:eclipse, :turns]
    defstruct [:eclipse, :turns]

    @type t :: %__MODULE__{
            eclipse: [EclipseSeason.t()],
            turns: GnssTurnSeasons.t()
          }
  end

  defmodule SeasonError do
    @moduledoc "Typed error returned by `Sidereon.EclipseSeason` functions."

    defexception [:kind, :detail, :message]

    @type t :: %__MODULE__{kind: atom(), detail: map(), message: String.t()}
  end

  @type constellation_entry ::
          {GnssAttitudeLaw.t() | nil, OrbitAttitudeTrajectory.t()}
          | %{required(:trajectory) => OrbitAttitudeTrajectory.t(), optional(:law) => GnssAttitudeLaw.t() | nil}

  @doc """
  Compute the Kouba (2009) beta limit `atan(orbital_rate / yaw_rate)` in
  radians below which nominal yaw steering exceeds `yaw_rate_rad_s`.
  """
  @spec yaw_rate_beta_limit_rad(number(), number()) :: {:ok, float()} | {:error, SeasonError.t()}
  def yaw_rate_beta_limit_rad(orbital_rate_rad_s, yaw_rate_rad_s)
      when is_number(orbital_rate_rad_s) and is_number(yaw_rate_rad_s) do
    case NIF.eclipse_season_yaw_rate_beta_limit_rad(orbital_rate_rad_s / 1.0, yaw_rate_rad_s / 1.0) do
      {:ok, value} -> {:ok, value}
      {:error, raw} -> {:error, decode_error(raw)}
    end
  end

  @doc "Return the noon, midnight/shadow, and low-beta turn limits of a GNSS attitude law."
  @spec gnss_turn_limits(GnssAttitudeLaw.t()) :: {:ok, GnssTurnLimits.t()} | {:error, SeasonError.t()}
  def gnss_turn_limits(law) do
    case NIF.eclipse_season_gnss_turn_limits(law) do
      {:ok, raw} -> {:ok, decode_turn_limits(raw)}
      {:error, raw} -> {:error, decode_error(raw)}
    end
  end

  @doc """
  Compute the instantaneous beta angle, Orekit penumbra/umbra switching
  functions, osculating orbit clearances, eccentricity, period, and noon/midnight
  angular rates for one inertial state sample.
  """
  @spec season_geometry(AttitudeSample.t() | map(), SeasonOptions.t() | keyword()) ::
          {:ok, SeasonGeometry.t()} | {:error, SeasonError.t()}
  @option_keys {@season_geometry_keys, other: true, error: :option_error}
  def season_geometry(%{position_m: pos, velocity_m_s: vel, sun_position_m: sun}, options \\ SeasonOptions.default()) do
    opts = encode_options(options)

    case NIF.eclipse_season_geometry(vec3(pos), vec3(vel), vec3(sun), opts) do
      {:ok, raw} -> {:ok, struct!(SeasonGeometry, raw)}
      {:error, raw} -> {:error, decode_error(raw)}
    end
  end

  @doc """
  Find the eclipse seasons of `trajectory` over `[start_s, end_s]` in time order.
  """
  @spec eclipse_seasons(OrbitAttitudeTrajectory.t(), number(), number(), SeasonOptions.t() | keyword()) ::
          {:ok, [EclipseSeason.t()]} | {:error, SeasonError.t()}
  @option_keys {@season_geometry_keys, other: true, error: :option_error}
  def eclipse_seasons(%OrbitAttitudeTrajectory{} = trajectory, start_s, end_s, options \\ SeasonOptions.default())
      when is_number(start_s) and is_number(end_s) do
    opts = encode_options(options)

    case NIF.eclipse_season_eclipse_seasons(
           OrbitAttitudeTrajectory.native(trajectory),
           start_s / 1.0,
           end_s / 1.0,
           opts
         ) do
      {:ok, list} -> {:ok, Enum.map(list, &decode_eclipse_season/1)}
      {:error, raw} -> {:error, decode_error(raw)}
    end
  end

  @doc """
  Find the GNSS yaw-turn seasons of `trajectory` under `law` over `[start_s, end_s]`.
  """
  @spec gnss_turn_seasons(
          GnssAttitudeLaw.t(),
          OrbitAttitudeTrajectory.t(),
          number(),
          number(),
          SeasonOptions.t() | keyword()
        ) :: {:ok, GnssTurnSeasons.t()} | {:error, SeasonError.t()}
  @option_keys {@season_geometry_keys, other: true, error: :option_error}
  def gnss_turn_seasons(
        law,
        %OrbitAttitudeTrajectory{} = trajectory,
        start_s,
        end_s,
        options \\ SeasonOptions.default()
      )
      when is_number(start_s) and is_number(end_s) do
    opts = encode_options(options)

    case NIF.eclipse_season_gnss_turn_seasons(
           law,
           OrbitAttitudeTrajectory.native(trajectory),
           start_s / 1.0,
           end_s / 1.0,
           opts
         ) do
      {:ok, raw} -> {:ok, decode_turn_seasons(raw)}
      {:error, raw} -> {:error, decode_error(raw)}
    end
  end

  @doc """
  Compute eclipse and yaw-turn seasons for a constellation of satellites serially.

  Each element of `satellites` is `{law_or_nil, %OrbitAttitudeTrajectory{}}` or
  `%{law: law_or_nil, trajectory: %OrbitAttitudeTrajectory{}}`; a satellite without a law
  has no turns. Returns
  `{:ok, results}` where each entry is `{:ok, %SatelliteSeasons{}}` or
  `{:error, %SeasonError{}}`, or `{:error, error}` if trajectory configuration
  itself is invalid. A window that ends before it starts is an error of the whole
  call too, also without satellites.
  """
  @spec constellation_seasons_serial([constellation_entry()], number(), number(), SeasonOptions.t() | keyword()) ::
          {:ok, [{:ok, SatelliteSeasons.t()} | {:error, SeasonError.t()}]} | {:error, SeasonError.t()}
  @option_keys {@season_geometry_keys, other: true, error: :option_error}
  def constellation_seasons_serial(satellites, start_s, end_s, options \\ SeasonOptions.default())
      when is_list(satellites) and is_number(start_s) and is_number(end_s) do
    run_constellation(:serial, satellites, start_s, end_s, options)
  end

  @doc """
  Compute eclipse and yaw-turn seasons for a constellation of satellites in parallel.

  Returns the same result order, bit-identical values and errors as
  `constellation_seasons_serial/4`.
  """
  @spec constellation_seasons_parallel([constellation_entry()], number(), number(), SeasonOptions.t() | keyword()) ::
          {:ok, [{:ok, SatelliteSeasons.t()} | {:error, SeasonError.t()}]} | {:error, SeasonError.t()}
  @option_keys {@season_geometry_keys, other: true, error: :option_error}
  def constellation_seasons_parallel(satellites, start_s, end_s, options \\ SeasonOptions.default())
      when is_list(satellites) and is_number(start_s) and is_number(end_s) do
    run_constellation(:parallel, satellites, start_s, end_s, options)
  end

  # ── Internal helpers ────────────────────────────────────────────────────────

  defp run_constellation(mode, satellites, start_s, end_s, options) do
    entries = Enum.map(satellites, &encode_constellation_entry/1)
    opts = encode_options(options)

    result =
      case mode do
        :serial -> NIF.eclipse_season_constellation_serial(entries, start_s / 1.0, end_s / 1.0, opts)
        :parallel -> NIF.eclipse_season_constellation_parallel(entries, start_s / 1.0, end_s / 1.0, opts)
      end

    case result do
      {:ok, items} ->
        decoded =
          Enum.map(items, fn
            {:ok, raw} -> {:ok, decode_satellite_seasons(raw)}
            {:error, raw} -> {:error, decode_error(raw)}
          end)

        {:ok, decoded}

      {:error, raw} ->
        {:error, decode_error(raw)}
    end
  end

  defp encode_constellation_entry({law, %OrbitAttitudeTrajectory{} = traj}) do
    {law, OrbitAttitudeTrajectory.native(traj)}
  end

  defp encode_constellation_entry(%{trajectory: %OrbitAttitudeTrajectory{} = traj} = entry) do
    {Map.get(entry, :law), OrbitAttitudeTrajectory.native(traj)}
  end

  defp vec3({x, y, z}), do: {x / 1.0, y / 1.0, z / 1.0}

  defp encode_options(%SeasonOptions{} = opts) do
    limit =
      case opts.limit do
        :penumbra -> :penumbra
        :umbra -> :umbra
        {:beta, rad} -> {:beta, rad / 1.0}
      end

    %{
      limit: limit,
      earth: opts.earth,
      scan_step_s: if(opts.scan_step_s, do: opts.scan_step_s / 1.0),
      time_tolerance_s: opts.time_tolerance_s / 1.0,
      shadow_passes: opts.shadow_passes,
      gm_m3_s2: opts.gm_m3_s2 / 1.0
    }
  end

  defp encode_options(opts) when is_list(opts) do
    SeasonOptions.default() |> struct!(opts) |> encode_options()
  end

  defp decode_eclipse_season(%{span: span, passes: passes}) do
    %EclipseSeason{
      span: struct!(SeasonSpan, span),
      passes: Enum.map(passes, &struct!(ShadowPass, &1))
    }
  end

  defp decode_turn_limit(nil), do: nil
  defp decode_turn_limit(%{} = raw), do: struct!(TurnLimit, raw)

  defp decode_turn_limits(%{noon: noon, midnight: midnight, low_beta: low_beta}) do
    %GnssTurnLimits{
      noon: decode_turn_limit(noon),
      midnight: decode_turn_limit(midnight),
      low_beta: decode_turn_limit(low_beta)
    }
  end

  defp decode_yaw_turn_season(%{mode: mode, limit: limit, span: span}) do
    %YawTurnSeason{mode: mode, limit: limit, span: struct!(SeasonSpan, span)}
  end

  defp decode_turn_seasons(%{noon: noon, midnight: midnight, low_beta: low_beta}) do
    %GnssTurnSeasons{
      noon: Enum.map(noon, &decode_yaw_turn_season/1),
      midnight: Enum.map(midnight, &decode_yaw_turn_season/1),
      low_beta: Enum.map(low_beta, &decode_yaw_turn_season/1)
    }
  end

  defp decode_satellite_seasons(%{eclipse: eclipse, turns: turns}) do
    %SatelliteSeasons{
      eclipse: Enum.map(eclipse, &decode_eclipse_season/1),
      turns: decode_turn_seasons(turns)
    }
  end

  defp decode_error(%{kind: :law, detail: %{error: law_err} = detail, message: message}) do
    %SeasonError{
      kind: :law,
      detail: %{detail | error: struct!(GnssAttitudeError, law_err)},
      message: message
    }
  end

  defp decode_error(%{} = raw), do: struct!(SeasonError, raw)

  defp option_error({:invalid_option, key}) do
    %SeasonError{
      kind: :invalid_option,
      detail: %{option: key},
      message: OptionKeys.message({:invalid_option, key})
    }
  end
end

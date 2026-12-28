defmodule Sidereon.GNSS.Scenario do
  @moduledoc """
  Deterministic synthetic GNSS observable scenarios.

  A scenario is a map or keyword list with

    * `:epochs` - `:start_j2000_s`, `:count` and `:cadence_s`
    * `:receiver` - `kind: :static_geodetic` with a `:position`, or
      `kind: :kinematic_waypoints` with `:waypoints` of `:offset_s`, `:position` and
      optionally `:velocity_ecef_m_s`. A position has `:lat_deg` and `:lon_deg`, or
      `:lat_rad` and `:lon_rad`, and `:height_m` (0 without it)
    * `:constellation` - `kind: :synthetic_keplerian` with `:satellites`, each with
      `:satellite_id`, `:semi_major_axis_m`, `:eccentricity`, `:epoch_j2000_s`, the angles
      `:inclination_deg`, `:raan_deg`, `:arg_perigee_deg` and `:mean_anomaly_deg` (or all in
      radians as `_rad`) and optionally `:clock_bias_s` and `:clock_drift_s_s`; or
      `kind: :external_products` with `:source`, a product identity, and the `:satellites`
      to take from it, such as `"G01"`
    * `:signals` - one entry for every `:system`, with `:code_observable`,
      `:phase_observable`, `:doppler_observable` and `:carrier_hz`, or none of the four for
      the C/A signal on 1575.42 MHz of GPS, Galileo, QZSS and SBAS; and optionally
      `:carrier_phase_bias_cycles`
    * `:error_budget` - optional: `:receiver_clock`, `:satellite_clock`, `:thermal_noise` and
      `:multipath`, each with `:enabled` and its values, `:ionosphere` (`kind: :off`,
      `:klobuchar` with `:alpha` and `:beta`, or `:supplied_ionex` with a product identity as
      `:source`), `:troposphere` (`kind: :off`, or `:saastamoinen_niell` with
      `:pressure_hpa`, `:temperature_k` and `:relative_humidity`) and
      `:elevation_mask_deg`
    * `:seed` - optional, the start of every random series

  A key that is missing returns `{:error, {:missing_field, key}}` and an unknown key or a
  value that cannot be taken `{:error, {:invalid_field, key}}`. The keys may be strings.
  A scenario may also be JSON text in the schema of the engine, with every field present.

  A product identity is a map with `:kind` (`:sp3`, `:broadcast`, `:tle` or `:ionex`),
  `:product_id`, a name of your choice, and `:content_digest`, which
  `source_fingerprint/3` and `ionex_fingerprint/1` give. A simulation over products compares
  the digests, so the scenario states which data it belongs to.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.NifCallback
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.Terms

  require NifCallback

  @typedoc "Synthetic scenario map or JSON text."
  @type scenario :: map() | keyword() | String.t()

  @typedoc "The identity of a product: `:kind`, `:product_id` and `:content_digest`."
  @type product_identity :: map() | keyword()

  @typedoc """
  Simulation result decoded from the deterministic core bytes.

  `:engine_version` contains the version of the engine, and the fingerprint covers it. The
  same scenario has another `:determinism_fingerprint` with another version of the package.
  """
  @type result :: %{
          schema_version: integer(),
          engine_version: String.t(),
          seed: integer(),
          receiver_truth: [map()],
          observations: map(),
          truth_terms: map(),
          determinism_fingerprint: non_neg_integer()
        }

  @type option ::
          {:source, {EphemerisSource.t(), product_identity()}}
          | {:ionex, {reference(), product_identity()}}
          | {:max_epochs, non_neg_integer()}

  @systems %{
    "Gps" => [:gps, "gps", "G"],
    "Glonass" => [:glonass, "glonass", "R"],
    "Galileo" => [:galileo, "galileo", "E"],
    "BeiDou" => [:beidou, "beidou", "C"],
    "Qzss" => [:qzss, "qzss", "J"],
    "Navic" => [:navic, "navic", "I"],
    "Sbas" => [:sbas, "sbas", "S"]
  }
  @system_names for {name, spellings} <- @systems, spelling <- [name | spellings], into: %{}, do: {spelling, name}
  # The systems with a C/A code on 1575.42 MHz whose observables are C1C, L1C and D1C.
  @l1_systems ["Gps", "Galileo", "Qzss", "Sbas"]
  @signal_keys [:code_observable, :phase_observable, :doppler_observable, :carrier_hz]

  @doc """
  Simulate a scenario and return decoded arrays.

  The `:observations` and `:truth_terms` entries contain contiguous arrays from
  the core scenario engine. For exact byte-for-byte determinism checks, use
  `simulate_bytes/2`, which has the options too.
  """
  @spec simulate(scenario(), [option()]) :: {:ok, result()} | {:error, term()}
  @option_keys [:source, :ionex, :max_epochs]
  def simulate(scenario, opts \\ []) do
    with {:ok, bytes, fingerprint} <- simulate_bytes(scenario, opts),
         {:ok, decoded} <- Jason.decode(bytes, keys: :atoms) do
      {:ok, Map.put(decoded, :determinism_fingerprint, fingerprint)}
    end
  end

  @doc """
  Simulate a scenario and return deterministic JSON bytes.

  Repeating this call with the same scenario and seed returns identical bytes
  from the core engine.

  ## Options

    * `:source` - `{source, identity}` for a scenario over `:external_products`: any
      ephemeris source of a position solve and the identity of what was loaded. An
      identity or a content other than that of the scenario returns
      `{:error, {:external_source_mismatch, field, expected, actual}}`. Without the option
      such a scenario returns `{:error, :external_source_required}`
    * `:ionex` - `{handle, identity}` for the ionosphere `:supplied_ionex`, a handle of
      `Sidereon.GNSS.Ionosphere.parse_ionex/1`. Without it such a scenario returns
      `{:error, :external_ionosphere_required}`
    * `:max_epochs` - the largest number of epochs to simulate (default:
      `default_max_epochs/0`). More return an error
  """
  @spec simulate_bytes(scenario(), [option()]) :: {:ok, binary(), non_neg_integer()} | {:error, term()}
  @option_keys [:source, :ionex, :max_epochs]
  def simulate_bytes(scenario, opts \\ []) do
    with {:ok, json} <- scenario_json(scenario),
         {:ok, source} <- source_option(opts[:source]),
         {:ok, ionex} <- ionex_option(opts[:ionex]),
         {:ok, limit} <- limit_option(opts[:max_epochs]) do
      case source do
        nil ->
          NIF.scenario_simulate_json(json, ionex, limit)

        {source, identity} ->
          NifCallback.call(NIF.scenario_simulate_with_source(json, source, identity, ionex, limit))
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :scenario_simulate)
  end

  @doc "The largest number of epochs that a simulation takes without `:max_epochs`."
  @spec default_max_epochs() :: pos_integer()
  def default_max_epochs, do: CoreDefaults.get(:scenario, :max_epochs)

  @doc "Check a scenario without simulating it."
  @spec validate(scenario()) :: :ok | {:error, term()}
  def validate(scenario) do
    with {:ok, json} <- scenario_json(scenario), do: NIF.scenario_validate(json)
  end

  @doc "The epochs of a scenario in seconds since J2000. `:max_epochs` is that of `simulate_bytes/2`."
  @spec epochs(scenario(), max_epochs: non_neg_integer()) :: {:ok, [float()]} | {:error, term()}
  @option_keys [:max_epochs]
  def epochs(scenario, opts \\ []) do
    with {:ok, json} <- scenario_json(scenario),
         {:ok, limit} <- limit_option(opts[:max_epochs]),
         do: NIF.scenario_epochs(json, limit)
  end

  @doc "The satellites of a scenario such as `\"G01\"`, in its order."
  @spec satellites(scenario()) :: {:ok, [String.t()]} | {:error, term()}
  def satellites(scenario) do
    with {:ok, json} <- scenario_json(scenario), do: NIF.scenario_satellites(json)
  end

  @doc """
  The `:content_digest` of an ephemeris source for a scenario over `:external_products`.

  The digest covers the states that the simulation reads from the source, so it belongs to
  this scenario. The scenario itself needs a `:content_digest` that is not empty, which this
  function does not compare. Takes the options `:ionex` and `:max_epochs` of
  `simulate_bytes/2`.
  """
  @spec source_fingerprint(scenario(), EphemerisSource.t(), [option()]) :: {:ok, String.t()} | {:error, term()}
  @option_keys [:ionex, :max_epochs]
  def source_fingerprint(scenario, source, opts \\ []) do
    with {:ok, json} <- scenario_json(scenario),
         {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, ionex} <- ionex_option(opts[:ionex]),
         {:ok, limit} <- limit_option(opts[:max_epochs]) do
      NifCallback.call(NIF.scenario_source_fingerprint(json, source, ionex, limit))
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :scenario_source_fingerprint)
  end

  @doc "The `:content_digest` of an IONEX product."
  @spec ionex_fingerprint(reference()) :: {:ok, String.t()} | {:error, term()}
  def ionex_fingerprint(handle) when is_reference(handle), do: NIF.scenario_ionex_fingerprint(handle)

  @doc """
  The simulated pseudoranges of one epoch as `{satellite_id, pseudorange_m}`, the
  observations of `Sidereon.GNSS.Positioning.solve/4`.

  `simulation` is the result of `simulate/2` or the bytes of `simulate_bytes/2`, and
  `epoch_index` counts from 0. A satellite with several signals gives its first one.
  """
  @spec spp_observations(result() | binary(), non_neg_integer()) ::
          {:ok, [{String.t(), float()}]} | {:error, term()}
  def spp_observations(simulation, epoch_index) do
    refused = {:error, {:invalid_input, :epoch_index}}

    with {:ok, index} <- Numbers.integer(epoch_index, :u32, on_error: fn _ -> {:invalid_input, :epoch_index} end),
         {:ok, bytes} <- simulation_bytes(simulation),
         {:ok, nil} <- NIF.scenario_spp_observations(bytes, index),
         do: refused
  end

  @doc """
  The simulated observations as a RINEX observation product.

  `simulation` is that of `spp_observations/2`.
  `Sidereon.GNSS.RINEX.Observations.to_rinex_string/1` writes the product as a file.
  """
  @spec to_rinex(result() | binary()) :: {:ok, Observations.t()} | {:error, term()}
  def to_rinex(simulation) do
    with {:ok, bytes} <- simulation_bytes(simulation),
         {:ok, handle} <- NIF.scenario_rinex_obs(bytes),
         do: {:ok, %Observations{handle: handle}}
  end

  defp simulation_bytes(bytes) when is_binary(bytes), do: {:ok, bytes}

  defp simulation_bytes(%{} = result) do
    with {:error, _} <- result |> Map.delete(:determinism_fingerprint) |> Jason.encode(),
         do: {:error, {:invalid_input, :simulation}}
  end

  defp simulation_bytes(_other), do: {:error, {:invalid_input, :simulation}}

  defp source_option(nil), do: {:ok, nil}

  defp source_option({source, identity}) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, identity} <- identity_option(identity, :source),
         do: {:ok, {source, identity}}
  end

  defp source_option(_other), do: {:error, {:invalid_option, :source}}

  defp ionex_option(nil), do: {:ok, nil}

  defp ionex_option({handle, identity}) when is_reference(handle) do
    with {:ok, identity} <- identity_option(identity, :ionex), do: {:ok, {handle, identity}}
  end

  defp ionex_option(_other), do: {:error, {:invalid_option, :ionex}}

  defp identity_option(identity, key) do
    %{kind: kind, product_id: product_id, content_digest: digest} = external_product(identity, key)
    {:ok, {kind, product_id, digest}}
  catch
    {:refused, _reason} -> {:error, {:invalid_option, key}}
  end

  defp limit_option(nil), do: {:ok, default_max_epochs()}
  defp limit_option(limit), do: Numbers.integer(limit, :u64, on_error: fn _ -> {:invalid_option, :max_epochs} end)

  defp scenario_json(text) when is_binary(text), do: {:ok, text}

  defp scenario_json(scenario) when is_map(scenario) or is_list(scenario) do
    scenario |> core_scenario() |> Jason.encode()
  catch
    {:refused, reason} -> {:error, reason}
  end

  defp scenario_json(_other), do: {:error, {:invalid_input, :scenario}}

  # The functions below give the fields of the scenario of the engine, and end with
  # `refuse/1` at the first value that it cannot have.
  defp core_scenario(scenario) do
    keys = [:schema_version, :seed, :epochs, :receiver, :constellation, :signals, :error_budget]
    fields = fields(scenario, keys, :scenario)

    %{
      schema_version: integer(fields, :schema_version, :u32, CoreDefaults.get(:scenario, :schema_version)),
      seed: integer(fields, :seed, :u64, CoreDefaults.get(:scenario, :seed)),
      epochs: epoch_range(required(fields, :epochs)),
      receiver: receiver(required(fields, :receiver)),
      constellation: constellation(required(fields, :constellation)),
      signals: list(fields, :signals, &signal/1),
      error_budget: error_budget(fields[:error_budget] || %{})
    }
  end

  defp epoch_range(epochs) do
    fields = fields(epochs, [:start_j2000_s, :count, :cadence_s], :epochs)

    %{
      start_j2000_s: number(fields, :start_j2000_s),
      count: integer(fields, :count, :u32),
      cadence_s: number(fields, :cadence_s)
    }
  end

  defp receiver(receiver) do
    case kind(receiver, :receiver) do
      "static_geodetic" ->
        fields = fields(receiver, [:kind, :position], :receiver)
        %{kind: "static_geodetic", position: position(required(fields, :position))}

      "kinematic_waypoints" ->
        fields = fields(receiver, [:kind, :waypoints], :receiver)
        %{kind: "kinematic_waypoints", waypoints: list(fields, :waypoints, &waypoint/1)}

      _other ->
        refuse({:invalid_field, :kind})
    end
  end

  defp position(position) do
    fields = fields(position, [:lat_deg, :lon_deg, :lat_rad, :lon_rad, :height_m], :position)
    %{lat_rad: angle(fields, :lat), lon_rad: angle(fields, :lon), height_m: number(fields, :height_m, 0.0)}
  end

  defp waypoint(waypoint) do
    fields = fields(waypoint, [:offset_s, :position, :velocity_ecef_m_s], :waypoints)
    velocity = if fields[:velocity_ecef_m_s], do: numbers(fields, :velocity_ecef_m_s, 3)

    %{
      offset_s: number(fields, :offset_s),
      position: position(required(fields, :position)),
      velocity_ecef_m_s: velocity
    }
  end

  defp constellation(constellation) do
    case kind(constellation, :constellation) do
      "synthetic_keplerian" ->
        fields = fields(constellation, [:kind, :satellites], :constellation)
        %{kind: "synthetic_keplerian", satellites: list(fields, :satellites, &kepler_orbit/1)}

      "external_products" ->
        fields = fields(constellation, [:kind, :source, :satellites], :constellation)

        %{
          kind: "external_products",
          source: external_product(required(fields, :source), :source),
          satellites: list(fields, :satellites, &satellite_id/1)
        }

      _other ->
        refuse({:invalid_field, :kind})
    end
  end

  defp kepler_orbit(orbit) do
    angles = for name <- [:inclination, :raan, :arg_perigee, :mean_anomaly], key <- angle_keys(name), do: key

    keys = [
      :satellite_id,
      :semi_major_axis_m,
      :eccentricity,
      :epoch_j2000_s,
      :clock_bias_s,
      :clock_drift_s_s | angles
    ]

    fields = fields(orbit, keys, :satellites)

    %{
      satellite_id: satellite_id(required(fields, :satellite_id)),
      semi_major_axis_m: number(fields, :semi_major_axis_m),
      eccentricity: number(fields, :eccentricity),
      inclination_rad: angle(fields, :inclination),
      raan_rad: angle(fields, :raan),
      arg_perigee_rad: angle(fields, :arg_perigee),
      mean_anomaly_rad: angle(fields, :mean_anomaly),
      epoch_j2000_s: number(fields, :epoch_j2000_s),
      clock_bias_s: number(fields, :clock_bias_s, 0.0),
      clock_drift_s_s: number(fields, :clock_drift_s_s, 0.0)
    }
  end

  defp signal(signal) do
    fields = fields(signal, [:system, :carrier_phase_bias_cycles | @signal_keys], :signals)
    system = system_name(required(fields, :system))

    # The four belong together: a code of one signal with the frequency of another is none.
    fields =
      if system in @l1_systems and not Enum.any?(@signal_keys, &is_map_key(fields, &1)),
        do: Enum.reduce(@signal_keys, fields, &Map.put(&2, &1, CoreDefaults.get(:scenario, &1))),
        else: fields

    %{
      system: system,
      code_observable: text(fields, :code_observable),
      phase_observable: text(fields, :phase_observable),
      doppler_observable: text(fields, :doppler_observable),
      carrier_hz: number(fields, :carrier_hz),
      carrier_phase_bias_cycles:
        number(fields, :carrier_phase_bias_cycles, CoreDefaults.get(:scenario, :carrier_phase_bias_cycles))
    }
  end

  defp error_budget(error_budget) do
    models = [:receiver_clock, :satellite_clock, :ionosphere, :troposphere, :thermal_noise, :multipath]
    fields = fields(error_budget, [:elevation_mask_deg | models], :error_budget)
    model = &(fields[&1] || %{})

    %{
      receiver_clock: clock(model.(:receiver_clock), :receiver_clock),
      satellite_clock: clock(model.(:satellite_clock), :satellite_clock),
      ionosphere: ionosphere(fields[:ionosphere] || %{kind: :off}),
      troposphere: troposphere(fields[:troposphere] || %{kind: :off}),
      thermal_noise:
        switched(model.(:thermal_noise), :thermal_noise, [
          :pseudorange_sigma_m,
          :carrier_phase_sigma_m,
          :doppler_sigma_hz
        ]),
      multipath: switched(model.(:multipath), :multipath, [:amplitude_m, :reflector_height_m, :phase_rad]),
      elevation_mask_deg: number(fields, :elevation_mask_deg, 0.0)
    }
  end

  defp clock(clock, name) do
    noise = :power_law_coefficients
    fields = switch_fields(clock, name, [:bias_s, :drift_s_s, noise])

    %{
      enabled: fields.enabled,
      bias_s: number(fields, :bias_s, 0.0),
      drift_s_s: number(fields, :drift_s_s, 0.0),
      power_law_coefficients: if(fields[noise], do: numbers(fields, noise, 5), else: List.duplicate(0.0, 5))
    }
  end

  defp switched(model, name, keys) do
    fields = switch_fields(model, name, keys)
    Map.new([{:enabled, fields.enabled} | Enum.map(keys, &{&1, number(fields, &1, 0.0)})])
  end

  # A value without `:enabled` would have no effect, so the two belong together.
  defp switch_fields(model, name, keys) do
    fields = fields(model, [:enabled | keys], name)

    case fields do
      %{enabled: enabled} when is_boolean(enabled) -> fields
      %{enabled: _other} -> refuse({:invalid_field, :enabled})
      _none when fields == %{} -> %{enabled: false}
      _values -> refuse({:missing_field, :enabled})
    end
  end

  defp ionosphere(model) do
    case kind(model, :ionosphere) do
      "off" ->
        fields(model, [:kind], :ionosphere)
        %{kind: "off"}

      "klobuchar" ->
        fields = fields(model, [:kind, :alpha, :beta], :ionosphere)
        %{kind: "klobuchar", alpha: numbers(fields, :alpha, 4), beta: numbers(fields, :beta, 4)}

      "supplied_ionex" ->
        fields = fields(model, [:kind, :source], :ionosphere)
        %{kind: "supplied_ionex", source: external_product(required(fields, :source), :source)}

      _other ->
        refuse({:invalid_field, :kind})
    end
  end

  defp troposphere(model) do
    keys = [:pressure_hpa, :temperature_k, :relative_humidity]

    case kind(model, :troposphere) do
      "off" ->
        fields(model, [:kind], :troposphere)
        %{kind: "off"}

      "saastamoinen_niell" ->
        fields = fields(model, [:kind | keys], :troposphere)
        Map.new([{:kind, "saastamoinen_niell"} | Enum.map(keys, &{&1, number(fields, &1)})])

      _other ->
        refuse({:invalid_field, :kind})
    end
  end

  defp external_product(product, name) do
    fields = fields(product, [:kind, :product_id, :content_digest], name)
    kind = kind(product, name)
    if kind not in ["sp3", "broadcast", "tle", "ionex"], do: refuse({:invalid_field, :kind})
    %{kind: kind, product_id: text(fields, :product_id), content_digest: text(fields, :content_digest)}
  end

  defp satellite_id(<<letter::binary-size(1), prn::binary>>) do
    case Integer.parse(String.trim(prn)) do
      {prn, ""} -> satellite(letter, prn)
      _other -> refuse({:invalid_field, :satellite_id})
    end
  end

  defp satellite_id(satellite) when is_map(satellite) or is_list(satellite) do
    fields = fields(satellite, [:system, :prn], :satellite_id)
    satellite(required(fields, :system), required(fields, :prn))
  end

  defp satellite_id(_other), do: refuse({:invalid_field, :satellite_id})

  defp satellite(system, prn), do: %{system: system_name(system), prn: integer(%{prn: prn}, :prn, :u8)}

  defp system_name(system), do: Map.get(@system_names, system) || refuse({:invalid_field, :system})

  defp kind(model, name) do
    fields = fields(model, nil, name)

    case required(fields, :kind) do
      kind when is_binary(kind) -> kind
      kind when is_atom(kind) -> Atom.to_string(kind)
      _other -> refuse({:invalid_field, :kind})
    end
  end

  # The stated values of a map or keyword list under the known `keys`, `nil` for any keys.
  defp fields(input, keys, name) do
    pairs =
      cond do
        is_struct(input) -> refuse({:invalid_field, name})
        is_map(input) -> Map.to_list(input)
        Keyword.keyword?(input) -> input
        true -> refuse({:invalid_field, name})
      end

    names = if keys, do: Map.new(keys, &{Atom.to_string(&1), &1}), else: %{"kind" => :kind}

    Enum.reduce(pairs, %{}, fn {key, value}, fields ->
      case Map.fetch(names, key_name(key)) do
        {:ok, known} when is_map_key(fields, known) -> refuse({:invalid_field, known})
        {:ok, _known} when is_nil(value) -> fields
        {:ok, known} -> Map.put(fields, known, value)
        :error when is_nil(keys) -> fields
        :error -> refuse({:invalid_field, key})
      end
    end)
  end

  defp key_name(key) when is_atom(key), do: Atom.to_string(key)
  defp key_name(key), do: key

  defp required(fields, key) do
    case fields do
      %{^key => value} -> value
      _missing -> refuse({:missing_field, key})
    end
  end

  defp list(fields, key, convert) do
    case required(fields, key) do
      [_ | _] = values -> if List.improper?(values), do: refuse({:invalid_field, key}), else: Enum.map(values, convert)
      _other -> refuse({:invalid_field, key})
    end
  end

  defp angle_keys(name), do: [:"#{name}_deg", :"#{name}_rad"]

  defp angle(fields, name) do
    [degrees, radians] = angle_keys(name)

    case fields do
      %{^degrees => _, ^radians => _} -> refuse({:invalid_field, degrees})
      %{^radians => _} -> number(fields, radians)
      _degrees -> number(fields, degrees) * :math.pi() / 180.0
    end
  end

  defp number(fields, key, default), do: if(is_map_key(fields, key), do: number(fields, key), else: default)
  defp number(fields, key), do: fields |> required(key) |> Numbers.finite_float() |> taken(key)

  defp numbers(fields, key, count) do
    value = required(fields, key)
    values = if is_tuple(value), do: Tuple.to_list(value), else: value

    if is_list(values) and not List.improper?(values) and length(values) == count,
      do: values |> Numbers.finite_float_list() |> taken(key),
      else: refuse({:invalid_field, key})
  end

  defp integer(fields, key, type, default),
    do: if(is_map_key(fields, key), do: integer(fields, key, type), else: default)

  defp integer(fields, key, type), do: fields |> required(key) |> Numbers.integer(type) |> taken(key)

  defp text(fields, key) do
    case Terms.text(required(fields, key), fn _ -> {:invalid_field, key} end) do
      {:ok, text} -> text
      {:error, reason} -> refuse(reason)
    end
  end

  defp taken({:ok, value}, _key), do: value
  defp taken({:error, _reason}, key), do: refuse({:invalid_field, key})

  @spec refuse(term()) :: no_return()
  defp refuse(reason), do: throw({:refused, reason})
end

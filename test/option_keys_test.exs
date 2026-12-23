defmodule Sidereon.OptionKeysTest do
  use ExUnit.Case, async: true

  alias Sidereon.Astro.Relative.State
  alias Sidereon.Drag
  alias Sidereon.EOP
  alias Sidereon.GNSS.ARAIM.Ism
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Data
  alias Sidereon.GNSS.Fusion
  alias Sidereon.GNSS.Ionosphere.TecGrid
  alias Sidereon.GNSS.Observables
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.PPPCorrections
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.RTK
  alias Sidereon.GNSS.RTK.MovingBaseline
  alias Sidereon.GNSS.SatelliteEvents
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SSR
  alias Sidereon.OrbitDetermination
  alias Sidereon.Propagator.Analytic
  alias Sidereon.Propagator.Analytic.BrouwerLyddanePropagator
  alias Sidereon.Propagator.Analytic.EcksteinHechlerPropagator
  alias Sidereon.Propagator.PropagationContext
  alias Sidereon.SpaceWeather
  alias Sidereon.Terrain
  alias Sidereon.Terrain.MmapTerrain
  alias Sidereon.Tides
  alias Sidereon.Validation.OptionKeys

  @fixtures Path.expand("fixtures", __DIR__)
  @lib Path.expand("../lib", __DIR__)
  @key :no_such_option
  @argument_names [:opts, :_opts, :options, :_options, :config]

  # Not options: a record the caller builds, or a function of another behaviour.
  @mean_conversion "a `MeanConversionOptions` struct"
  @not_options %{
    {Analytic, :eckstein_hechler_mean_elements, 3} => @mean_conversion,
    {Analytic, :eckstein_hechler_mean_elements_with_terms, 4} => @mean_conversion,
    {Analytic, :brouwer_lyddane_mean_elements, 3} => @mean_conversion,
    {Analytic, :brouwer_lyddane_mean_elements_with_orekit_terms, 3} => @mean_conversion,
    {EcksteinHechlerPropagator, :new, 3} => @mean_conversion,
    {EcksteinHechlerPropagator, :new_with_terms, 4} => @mean_conversion,
    {BrouwerLyddanePropagator, :new, 4} => @mean_conversion,
    {BrouwerLyddanePropagator, :new_with_orekit_terms, 4} => @mean_conversion,
    {Ism, :new, 2} => "the second argument is a list of satellites",
    {Sidereon.GNSS.Ntrip.Stream, :init, 1} => "the start argument the stream hands to itself"
  }

  # Functions that check their options in a test of their own.
  @own_test Path.expand("validation_options_47_test.exs", __DIR__)

  test "every public function with options refuses an unknown key" do
    own = own_test_labels()
    calls = calls()
    functions = option_functions()

    missing =
      for {module, name, arity, _position} = function <- functions,
          not is_map_key(@not_options, {module, name, arity}),
          label = "#{inspect(module)}.#{name}/#{arity}",
          reason = refusal(function, functions, calls),
          reason != :refused,
          not Enum.any?(own, &String.ends_with?(String.replace(label, "!", ""), "." <> &1)),
          do: {label, reason}

    assert missing == [], inspect(missing, pretty: true, limit: :infinity, printable_limit: 200)
  end

  test "the list of public functions with options is not empty by mistake" do
    functions = Enum.map(option_functions(), fn {module, name, arity, _position} -> {module, name, arity} end)

    assert length(functions) > 400

    for function <- [
          {Sidereon.GNSS.Positioning, :solve, 4},
          {Sidereon.Propagator, :propagate, 3},
          {QC, :fde, 4},
          {MovingBaseline, :solve_epochs, 2}
        ] do
      assert function in functions
    end
  end

  describe "the check" do
    defmodule Sample do
      use OptionKeys

      @option_keys [:a, :b]
      def plain(x, opts \\ []), do: {:ok, {x, opts}}

      @option_keys {[:a], at: 0, other: true}
      def first(opts, x), do: {:ok, {x, opts}}

      @option_keys {[:a], other: :strings}
      def names(opts), do: {:ok, opts}

      @option_keys {[:a], raise: true}
      def bare(opts), do: opts

      @option_keys {[:a], numbers: false}
      def own_numbers(opts), do: {:ok, opts}
    end

    defmodule Unstated do
      use OptionKeys, nil: :unstated

      @option_keys [:a, :b]
      def plain(x, opts \\ []), do: {:ok, {x, opts}}

      @option_keys [:a]
      def guarded(x, opts) when is_integer(x), do: {:ok, {x, opts}}
      def guarded(x, _opts) when is_map(x), do: {:ok, Keyword.fetch!(x, :a)}
    end

    test "names the key and lets known ones through" do
      assert Sample.plain(1) == {:ok, {1, []}}
      assert Sample.plain(1, a: 2) == {:ok, {1, [a: 2]}}
      assert Sample.plain(1, a: 2, c: 3) == {:error, {:invalid_option, :c}}
      assert Sample.plain(1, %{a: 2}) == {:error, {:invalid_option, :opts}}
      assert Sample.plain(1, [1]) == {:error, {:invalid_option, :opts}}
      assert_raise ArgumentError, ~r/:c/, fn -> Sample.bare(c: 1) end
    end

    test "drops options that are nil where the module says so" do
      assert Unstated.plain(1, a: nil, b: 2) == {:ok, {1, [b: 2]}}
      assert Unstated.plain(1, c: nil) == {:error, {:invalid_option, :c}}
      assert Sample.plain(1, a: nil) == {:ok, {1, [a: nil]}}
    end

    test "the error of a call that fits no clause names the public function" do
      error = assert_raise FunctionClauseError, fn -> Unstated.guarded("x", a: 1) end
      assert Exception.message(error) == "no function clause matching in #{inspect(Unstated)}.guarded/2"

      # An error of another function keeps its name.
      error = assert_raise FunctionClauseError, fn -> Unstated.guarded(%{}, a: 1) end
      refute Exception.message(error) =~ "guarded"
    end

    test "nil, equal numbers and lists for tuples agree with a value" do
      settings = [a: 1.0, b: {0.0, 0.0}, c: %{x: 1.0}]
      assert OptionKeys.idle([a: 1, b: [0, 0], c: %{x: 1}], settings) == :ok
      assert OptionKeys.idle([a: nil, b: nil, c: nil], [:a, :b, :c]) == :ok
      assert OptionKeys.idle([b: {0.0, 1.0}], settings) == {:error, {:invalid_option, :b}}
      assert OptionKeys.idle(%{a: 2}, settings, :unsupported_option) == {:error, {:unsupported_option, :a}}
    end

    test "takes a map or a struct where the function does" do
      assert Sample.first(%{a: 1}, 2) == {:ok, {2, %{a: 1}}}
      assert Sample.first(%{b: 1}, 2) == {:error, {:invalid_option, :b}}
      assert Sample.first(%URI{}, 2) == {:ok, {2, %URI{}}}
      assert Sample.names(%{"a" => 1}) == {:ok, %{"a" => 1}}
      assert Sample.names(%{"b" => 1}) == {:error, {:invalid_option, "b"}}
      assert Sample.first(%{"a" => 1}, 2) == {:error, {:invalid_option, "a"}}
    end

    test "refuses an integer that is no float" do
      huge = Integer.pow(10, 400)
      assert Sample.plain(1, a: huge) == {:error, {:invalid_option, :a}}
      assert Sample.plain(1, b: {1.0, -huge}) == {:error, {:invalid_option, :b}}
      assert Sample.own_numbers(a: huge) == {:ok, [a: huge]}
    end
  end

  # The refusal of the unknown key, first with nothing for the other arguments,
  # which is enough where the options are read first, then in a full call.
  defp refusal({module, name, arity, position}, functions, calls) do
    Code.ensure_loaded!(module)
    nothing = for index <- 0..(arity - 1), do: if({module, name, arity, index} in functions, do: [])

    with {:accepted, _result} <- call(module, name, List.replace_at(nothing, position, [{@key, 1}])),
         {:ok, arguments} <- Map.fetch(calls, {module, name |> Atom.to_string() |> String.trim_trailing("!")}) do
      call(module, name, List.insert_at(arguments, position, [{@key, 1}]))
    else
      :error -> :not_called
      result -> result
    end
  end

  # The other arguments of the functions that read one of them before the options.
  defp calls do
    epoch = ~N[2020-06-24 12:00:00]
    receiver = {4_484_127.992325785, 550_581.6865701446, 4_487_560.540900275}
    j2000_s = 646_315_200.0
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    sp3 = SP3.load!(Path.join(@fixtures, "sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"))
    samples = SP3.precise_ephemeris_samples(sp3)
    {:ok, finals} = EOP.parse_finals2000a(File.read!(Path.join(@fixtures, "eop/finals2000A_daily_excerpt.txt")))
    {:ok, c04} = EOP.parse_eop_20_c04(File.read!(Path.join(@fixtures, "eop/eopc04_20_excerpt.txt")))
    {:ok, leaps} = EOP.parse_leap_seconds_list(File.read!(Path.join(@fixtures, "eop/iers_leap-seconds.list")))
    {:ok, weather} = SpaceWeather.parse(File.read!(Path.join(@fixtures, "space_weather/drag_arc.csv")))
    {:ok, dted} = Terrain.dted(Path.join(@fixtures, "dted/tiles"))
    {:ok, mapped} = MmapTerrain.from_dted_tree(Path.join(@fixtures, "dted/tiles"))
    {:ok, grid} = TecGrid.new([0.0, 1.0e9], [0.0, 10.0], [0.0, 40.0], [0.0, 4.0, 100.0, 104.0, 0.0, 4.0, 100.0, 104.0])
    {:ok, drag} = Drag.from_bc_factor(0.02)
    state = %State{epoch_tdb_seconds: 0.0, position_km: {7000.0, 0.0, 0.0}, velocity_km_s: {0.0, 7.5, 0.0}}
    context = PropagationContext.new()
    observations = [{"G01", 21_000_000.0}]
    observer = %{position_ecef_m: receiver}
    satellite = {15_000_000.0, 10_000_000.0, 18_000_000.0}
    seed = %{position_m: satellite, velocity_m_s: {0.0, 0.0, 0.0}}

    inertial = %{
      t_j2000_s: 0.0,
      position_ecef_m: {6_378_137.0, 0.0, 0.0},
      velocity_ecef_mps: {0.0, 0.0, 0.0},
      attitude_body_to_ecef: [{1.0, 0.0, 0.0}, {0.0, 1.0, 0.0}, {0.0, 0.0, 1.0}],
      covariance_diagonal: List.duplicate(1.0, 15)
    }

    {:ok, filter} = Fusion.new(inertial)
    {:ok, filter_bytes} = Fusion.encode_state(filter)

    fits =
      for name <- ~w[fit_sp3_precise_orbit fit_sp3_ecef_precise_orbit], into: %{} do
        {name, [sp3, "G01"]}
      end

    fits =
      Map.merge(fits, %{
        "fit_sp3_precise_orbit_with_initial_state" => [sp3, "G01", seed],
        "fit_sp3_precise_orbits" => [sp3, ["G01"]],
        "fit_sp3_ecef_precise_orbits" => [sp3, ["G01"]],
        "fit_all_sp3_precise_orbits" => [sp3],
        "fit_all_sp3_ecef_precise_orbits" => [sp3],
        "fit_precise_ephemeris_sample_orbit" => [samples, "G01"],
        "fit_precise_ephemeris_sample_orbit_with_initial_state" => [samples, "G01", seed],
        "fit_precise_ephemeris_sample_orbits" => [samples, ["G01"]],
        "fit_precise_ephemeris_state_sample_orbit" => [[], "G01"],
        "fit_precise_ephemeris_state_sample_orbits" => [[], ["G01"]]
      })

    fits =
      for {name, arguments} <- fits,
          {suffix, last} <- [{"", []}, {"_with_validity", [:strict]}],
          into: %{},
          do: {{OrbitDetermination, name <> suffix}, arguments ++ last}

    finals_calls = %{
      "to_ut1_entries" => [finals],
      "to_iers2010_samples" => [finals],
      "to_iers2010_provider" => [finals],
      "to_iers2010_provider_with_leap_seconds" => [finals, leaps],
      "to_polar_motion_samples" => [finals, leaps],
      "to_polar_motion_provider" => [finals, leaps],
      "bracket_iers2010_samples" => [finals, 60_310]
    }

    tables =
      for {name, [_ | rest]} <- finals_calls,
          {module, table} <- [{EOP.FinalsTable, finals}, {EOP.C04Table, c04}],
          into: %{},
          do: {{module, name}, [table | rest]}

    %{
      {Sidereon.Atmosphere, "density"} => [
        %{latitude: 40.0, longitude: -105.0, altitude_km: 400.0},
        ~U[2024-01-01 12:00:00Z]
      ],
      {Drag, "estimate_decay"} => [state, drag],
      {Drag, "estimate_decay_with_context"} => [state, drag, context],
      {Drag, "estimate_decay_with_source_and_context"} => [state, drag, weather, context],
      {Data, "fetch_constellation"} => [:gps, []],
      {Data, "fetch_celestrak_gp"} => [{:catnr, 25_544}, []],
      {PPPCorrections, "build"} => [sp3, [], receiver],
      {Data, "predicted_ionex"} => [:cod_prd1, ~D[2024-01-01]],
      {Fusion, "new"} => [inertial],
      {Fusion, "from_state_bytes"} => [filter_bytes],
      {Positioning, "solve_with_doppler"} => [sp3, observations, [], {{2020, 6, 25}, {0, 0, 0}}],
      {Positioning, "solve_with_placement_pseudoranges"} => [
        sp3,
        observations,
        Positioning.SppPlacementOptions.new(observations),
        {{2020, 6, 25}, {0, 0, 0}}
      ],
      {Fusion, "with_config"} => [inertial],
      {Fusion, "from_encoded_state"} => [filter_bytes],
      {TecGrid, "vtec_at_pierce_point"} => [grid, 0, 10.0, 2.5],
      {TecGrid, "tec_xyz"} => [grid, 0, satellite, receiver, & &1],
      {TecGrid, "iono_delay_xyz"} => [grid, 0, 1.0e9, satellite, receiver, & &1],
      {Observables, "predict_all"} => [sp3, receiver, epoch],
      {Observables, "predict_batch"} => [sp3, [{"G21", receiver, epoch}]],
      {Observables, "predict_batch_detailed"} => [sp3, [{"G21", receiver, epoch}]],
      {Interpolant, "from_samples_with_accuracy"} => [samples, []],
      {RTK, "double_differences"} => [[], []],
      {RTK.MovingBaseline, "solve_epochs"} => [[]],
      {SatelliteEvents, "sp3_orbit_events"} => [[sp3]],
      {SBAS, "try_position_optional_clock_selected_at_j2000_s"} => [nav, SBAS.new(), "S120", "G02", j2000_s, j2000_s],
      {SSR, "try_position_optional_clock_selected_at_j2000_s"} => [nav, SSR.new(), "G02", j2000_s, j2000_s],
      {SP3, "load"} => [Path.join(@fixtures, "sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3")],
      {SP3, "check_continuity"} => [sp3],
      {SP3, "continuity_verdict"} => [sp3, j2000_s, j2000_s + 900.0],
      {SP3, "merge"} => [[sp3, sp3]],
      {SP3, "merge_input_identity"} => [[]],
      {SP3, "precise_interpolant_artifact_bytes"} => [sp3],
      {SP3, "to_sp3_string"} => [sp3],
      {SP3, "to_sp3_string_with_rounding"} => [sp3],
      {SP3, "to_sp3_string_with_accuracy_rounding"} => [sp3, :conservative],
      {Terrain, "height_m"} => [dted, -106.5, 36.5],
      {Terrain, "height_m_with_options"} => [dted, -106.5, 36.5],
      {MmapTerrain, "height_m"} => [mapped, -106.5, 36.5],
      {MmapTerrain, "orthometric_height_m"} => [mapped, -106.5, 36.5],
      {MmapTerrain, "ellipsoidal_height_m"} => [mapped, -106.5, 36.5],
      {MmapTerrain, "height_batch"} => [mapped, [{-106.5, 36.5}]],
      {Tides, "station_displacement"} => [observer, epoch],
      {Tides, "station_tide_displacement"} => [observer, epoch],
      {Tides, "station_displacement_with_validity"} => [observer, epoch, :strict],
      {Tides, "station_tide_displacement_with_validity"} => [observer, epoch, :strict],
      {Tides, "station_displacement_batch"} => [observer, [epoch]],
      {Tides, "station_displacement_batch_with_validity"} => [observer, [epoch], :strict]
    }
    |> Map.merge(fits)
    |> Map.merge(tables)
  end

  defp call(module, name, arguments) do
    result = apply(module, name, arguments)
    if refused?(result), do: :refused, else: {:accepted, result}
  rescue
    error in ArgumentError -> if mentions?(error.message), do: :refused, else: {:accepted, error}
    error -> {:accepted, error}
  end

  defp refused?({:error, reason}), do: mentions?(inspect(reason, limit: :infinity))
  defp refused?({:error, reason, _}), do: mentions?(inspect(reason))
  # One result per row: every row carries the refusal.
  defp refused?([_ | _] = rows), do: Enum.all?(rows, &refused?/1)
  defp refused?(%{} = rows) when map_size(rows) > 0, do: rows |> Map.values() |> Enum.all?(&refused?/1)
  defp refused?(_result), do: false

  # The orbit fits name no key.
  defp mentions?(":invalid_option"), do: true
  defp mentions?(text), do: text =~ Atom.to_string(@key) or text =~ "unknown_option"

  defp own_test_labels do
    ~r/\{"([\w.]+\/\d+)"/ |> Regex.scan(File.read!(@own_test), capture: :all_but_first) |> List.flatten()
  end

  defp option_functions do
    for file <- Path.wildcard(Path.join(@lib, "**/*.ex")),
        Path.basename(file) != "nif.ex",
        not String.contains?(file, "/validation/"),
        function <- file |> File.read!() |> Code.string_to_quoted!() |> functions([]),
        uniq: true,
        do: function
  end

  defp functions({:defmodule, _, [{:__aliases__, _, names}, [do: body]]}, outer), do: functions(body, outer ++ names)

  defp functions({:__block__, _, expressions}, module) do
    {found, _hidden?, hidden} =
      Enum.reduce(expressions, {[], false, MapSet.new()}, fn
        {:@, _, [{:doc, _, [false]}]}, {found, _, hidden} ->
          {found, true, hidden}

        {:@, _, [{:doc, _, _}]}, {found, _, hidden} ->
          {found, false, hidden}

        {:def, _, _} = expression, {found, hidden?, hidden} ->
          hidden = if hidden?, do: MapSet.put(hidden, signature(expression, module)), else: hidden
          {option_function(expression, module) ++ found, false, hidden}

        expression, {found, hidden?, hidden} ->
          {functions(expression, module) ++ found, hidden?, hidden}
      end)

    if internal?(expressions), do: [], else: Enum.reject(found, &(Tuple.delete_at(&1, 3) in hidden))
  end

  defp functions(_expression, _module), do: []

  defp option_function(expression, module) do
    {module, name, arity} = signature(expression, module)

    for {argument, position} <- Enum.with_index(arguments(expression)),
        options?(argument),
        do: {module, name, arity, position}
  end

  defp signature(expression, module),
    do: {Module.concat(module), expression |> head() |> elem(0), length(arguments(expression))}

  defp head({:def, _, [{:when, _, [head | _]} | _]}), do: head
  defp head({:def, _, [head | _]}), do: head

  defp arguments(expression) do
    case head(expression) do
      {_name, _, arguments} when is_list(arguments) -> arguments
      _head -> []
    end
  end

  defp internal?(expressions), do: Enum.any?(expressions, &match?({:@, _, [{:moduledoc, _, [false]}]}, &1))

  defp options?({:\\, _, [argument, default]}), do: options?(argument) or default == []

  defp options?({name, _, context}) when is_atom(context), do: name in @argument_names

  defp options?(_argument), do: false
end

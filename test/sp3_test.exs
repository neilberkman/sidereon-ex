defmodule Sidereon.GNSS.SP3Test do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.{Observables, PreciseEphemeris, SP3, Time}
  alias Sidereon.GNSS.PreciseEphemeris.{Interpolant, InterpolantArtifact, StateBatch}
  alias Sidereon.GNSS.PreciseEphemerisSample
  alias Sidereon.GNSS.Time.{ExactEpoch, ExactEpochQuery}

  # Minimal but standards-shaped SP3-c position+clock file with two GPS sats and
  # two epochs (mirrors the astrodynamics-gnss parser fixture). G01 has a clock
  # estimate at both epochs; G02's second epoch is a missing-orbit (all-zero)
  # record.
  @sp3c """
  #cP2020  6 24  0  0  0.00000000       2 ORBIT IGS14 FIT  TST
  ## 2111 432000.00000000   900.00000000 59024 0.0000000000000
  +    2   G01G02  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0
  ++         0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0
  %c G  cc GPS ccc cccc cccc cccc cccc ccccc ccccc ccccc ccccc
  %c cc cc ccc ccc cccc cccc cccc cccc ccccc ccccc ccccc ccccc
  %f  1.2500000  1.025000000  0.00000000000  0.000000000000000
  %f  0.0000000  0.000000000  0.00000000000  0.000000000000000
  %i    0    0    0    0      0      0      0      0         0
  %i    0    0    0    0      0      0      0      0         0
  /* TEST SP3-c FIXTURE
  *  2020  6 24  0  0  0.00000000
  PG01  15000.000000 -20000.000000   5000.000000    123.456789
  PG02  -1234.567890   2345.678901  -3456.789012 999999.999999
  *  2020  6 24  0 15  0.00000000
  PG01  15100.000000 -20100.000000   5100.000000   -987.654321
  PG02      0.000000      0.000000      0.000000    100.000000
  EOF
  """

  # The same header and G01 track over eleven 15-minute epochs, 00:00 through
  # 02:30, the node count the position interpolator takes (RTKLIB pephpos's
  # NMAX + 1). G01 moves 100 km per epoch on each axis from the first record.
  defp sp3c_eleven_epochs do
    sp3c_eleven_epochs("2020  6 24", "GPS", "  900.00000000", fn index ->
      minutes = index * 15
      hour = minutes |> div(60) |> Integer.to_string() |> String.pad_leading(2)
      minute = minutes |> rem(60) |> Integer.to_string() |> String.pad_leading(2)
      "#{hour} #{minute}  0.00000000"
    end)
  end

  defp sp3c_fractional_utc_epochs(date) do
    sp3c_eleven_epochs(date, "UTC", "    1.00000000", &"12  0 #{46 + &1}.12345678")
  end

  defp sp3c_eleven_epochs(date, scale, interval, clock) do
    header = [
      "#cP#{date} #{clock.(0)}      11 ORBIT IGS14 FIT  TST",
      "## 2111 432000.00000000 #{interval} 59024 0.0000000000000",
      "+    1   G01  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
      "++         0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
      "%c G  cc #{scale} ccc cccc cccc cccc cccc ccccc ccccc ccccc ccccc",
      "%c cc cc ccc ccc cccc cccc cccc cccc ccccc ccccc ccccc ccccc",
      "%f  1.2500000  1.025000000  0.00000000000  0.000000000000000",
      "%f  0.0000000  0.000000000  0.00000000000  0.000000000000000",
      "%i    0    0    0    0      0      0      0      0         0",
      "%i    0    0    0    0      0      0      0      0         0",
      "/* TEST SP3-c FIXTURE, ELEVEN EPOCHS"
    ]

    records =
      Enum.flat_map(0..10, fn index ->
        step = 100.0 * index

        [
          "*  #{date} #{clock.(index)}",
          "PG01" <>
            fmt(15_000.0 + step) <>
            fmt(-20_000.0 - step) <> fmt(5_000.0 + step) <> fmt(123.456789 + index)
        ]
      end)

    Enum.join(header ++ records ++ ["EOF", ""], "\n")
  end

  defp sp3d_velocity_fixture do
    header = [
      "#dV2020  6 24  0  0  0.00000000       1 ORBIT IGS14 FIT  TST",
      "## 2111 432000.00000000   900.00000000 59024 0.0000000000000",
      "+    1   G05  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
      "++         0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
      "%c M  cc GPS ccc cccc cccc cccc cccc ccccc ccccc ccccc ccccc",
      "%c cc cc ccc ccc cccc cccc cccc cccc ccccc ccccc ccccc ccccc",
      "%f  1.2500000  1.025000000  0.00000000000  0.000000000000000",
      "%f  0.0000000  0.000000000  0.00000000000  0.000000000000000",
      "%i    0    0    0    0      0      0      0      0         0",
      "%i    0    0    0    0      0      0      0      0         0",
      "/* TEST SP3-d VELOCITY FIXTURE",
      "*  2020  6 24  0  0  0.00000000"
    ]

    records = [
      "PG05" <> fmt(10_000.0) <> fmt(-20_000.0) <> fmt(5_000.0) <> fmt(10.0) <> all_flags(),
      "VG05" <> fmt(10_000.0) <> fmt(-20_000.0) <> fmt(30_000.0) <> fmt(1.0)
    ]

    Enum.join(header ++ records ++ ["EOF", ""], "\n")
  end

  defp fmt(v), do: :io_lib.format(~c"~14.6f", [v]) |> IO.iodata_to_binary()
  defp all_flags, do: String.duplicate(" ", 14) <> "EP  MP"

  describe "parse/1" do
    test "parses an in-memory SP3-c buffer into a handle" do
      assert {:ok, %SP3{} = sp3} = SP3.parse(@sp3c)
      assert is_reference(sp3.handle)
      # Header time scale comes from the %c descriptor (GPS -> GPST).
      assert sp3.time_scale == "GPST"
    end

    test "returns an error tuple on a malformed buffer" do
      assert {:error, _reason} = SP3.parse("not an sp3 file\n")
    end
  end

  describe "load/1 and load!/1" do
    setup do
      path =
        Path.join(
          System.tmp_dir!(),
          "sidereon_sp3_test_#{System.unique_integer([:positive])}.sp3"
        )

      File.write!(path, @sp3c)
      on_exit(fn -> File.rm(path) end)
      {:ok, path: path}
    end

    test "load/1 returns {:ok, handle} for a real file", %{path: path} do
      assert {:ok, %SP3{}} = SP3.load(path)
    end

    test "load/1 returns {:error, _} for a missing path" do
      assert {:error, :enoent} = SP3.load("/no/such/sp3/file.sp3")
    end

    test "load!/1 returns the handle", %{path: path} do
      assert %SP3{} = SP3.load!(path)
    end

    test "load!/1 raises on a missing path" do
      assert_raise ArgumentError, fn -> SP3.load!("/no/such/sp3/file.sp3") end
    end
  end

  describe "position/3" do
    setup do
      {:ok, sp3} = SP3.parse(sp3c_eleven_epochs())
      {:ok, sp3: sp3}
    end

    test "refuses a query fewer than eleven nodes serve, naming the satellite and counts" do
      {:ok, two_epochs} = SP3.parse(@sp3c)

      assert {:error, {:insufficient_precise_nodes, "G01", 2, 11}} =
               SP3.position(two_epochs, "G01", ~N[2020-06-24 00:00:00])
    end

    test "evaluates at a node epoch, returning ITRF meters + clock seconds", %{sp3: sp3} do
      # First epoch is a spline node, so the value equals the parsed record,
      # converted km -> m and clock us -> s.
      assert {:ok, state} = SP3.position(sp3, "G01", ~N[2020-06-24 00:00:00])
      assert_in_delta state.x_m, 15_000_000.0, 1.0e-3
      assert_in_delta state.y_m, -20_000_000.0, 1.0e-3
      assert_in_delta state.z_m, 5_000_000.0, 1.0e-3
      assert_in_delta state.clock_s, 123.456789e-6, 1.0e-15
    end

    test "exposes the parsed SP3 node coverage", %{sp3: sp3} do
      {:ok, start_s} = Time.epoch_to_j2000_seconds(~N[2020-06-24 00:00:00])
      {:ok, end_s} = Time.epoch_to_j2000_seconds(~N[2020-06-24 02:30:00])

      assert SP3.coverage(sp3) == %{
               start_j2000_s: start_s / 1.0,
               end_j2000_s: end_s / 1.0,
               time_scale: "GPST"
             }
    end

    defp utc_epochs(first, second, third) do
      sp3c_eleven_epochs()
      |> String.replace("cc GPS", "cc UTC")
      |> String.replace("2020  6 24  0  0  0.00000000", first)
      |> String.replace("2020  6 24  0 15  0.00000000", second)
      |> String.replace("2020  6 24  0 30  0.00000000", third)
      |> String.replace("2020  6 24", binary_part(third, 0, 10))
    end

    defp glo_leap_epochs(first, second, third) do
      first
      |> utc_epochs(second, third)
      |> String.replace("cc UTC", "cc GLO")
      |> then(fn bytes ->
        Regex.replace(~r/^(\*  \d{4} .{5})  ([012]) (?!59)/m, bytes, fn _, prefix, hour ->
          "#{prefix}  #{String.to_integer(hour) + 3} "
        end)
      end)
    end

    test "UTC leap labels select their own records through midnight" do
      bytes = utc_epochs("2016 12 31 23 59 60.00000000", "2016 12 31 23 59 60.25000000", "2017  1  1  0  0  0.00000000")

      assert {:ok, product} = SP3.parse(bytes)
      labels = [{{2016, 12, 31}, {23, 59, 60}}, {{2016, 12, 31}, {23, 59, 60.25}}, ~N[2017-01-01 00:00:00]]

      for {label, index} <- Enum.with_index(labels) do
        assert {:ok, record} = SP3.state(product, "G01", index)
        assert {:ok, query} = SP3.position(product, "G01", label)
        assert query.clock_s === record.clock_s
      end

      assert {:error, :invalid_epoch} = SP3.position(product, "G01", {{2017, 1, 1}, {23, 59, 60}})

      midnight = String.replace(bytes, ~r/^\*  2016.*\nPG01.*\n/m, "")
      assert {:ok, next_day} = SP3.parse(midnight)
      assert {:error, :outside_coverage} = SP3.position(next_day, "G01", hd(labels))
    end

    test "UTC coverage includes the fractional extension of the last minute of 1971" do
      bytes = utc_epochs("1971 12 31 23 59 60.05000000", "1972  1  1  0  0  0.00000000", "1972  1  1  0 30  0.00000000")
      assert {:ok, product} = SP3.parse(bytes)
      leap = {{1971, 12, 31}, {23, 59, 60.05}}
      assert SP3.covers_epoch?(product, leap)
      assert SP3.covers_epoch?(product, ~N[1972-01-01 00:00:00])
      [first, second | _] = SP3.civil_epochs_j2000_seconds(product)
      assert first < second
      assert {:ok, record} = SP3.state(product, "G01", 0)
      assert {:ok, state} = SP3.position(product, "G01", leap)
      assert state.clock_s === record.clock_s
      assert {:error, :invalid_epoch} = SP3.position(product, "G01", {{1971, 12, 31}, {23, 59, 60.2}})
    end

    test "UTC linearly interpolates a historical leap second absent from the product" do
      bytes = utc_epochs("1978 12 31 23 59 59.00000000", "1979  1  1  0  0  0.00000000", "1979  1  1  0  0  1.00000000")
      assert {:ok, product} = SP3.parse(bytes)
      assert {:ok, before} = SP3.state(product, "G01", 0)
      assert {:ok, after_leap} = SP3.state(product, "G01", 1)
      assert {:ok, state} = SP3.position(product, "G01", {{1978, 12, 31}, {23, 59, 60}})
      assert state.clock_s === (before.clock_s + after_leap.clock_s) / 2
    end

    test "UTC queries reject the skipped end of July 1961 even with extrapolation" do
      bytes = utc_epochs("1961  7 31 23 59 59.94000000", "1961  8  1  0  0  0.00000000", "1961  8  1  0 30  0.00000000")
      assert {:ok, product} = SP3.parse(bytes)
      missing = {{1961, 7, 31}, {23, 59, 59.97}}
      assert {:error, :invalid_epoch} = SP3.position(product, "G01", missing, extrapolate: true)
      refute SP3.covers_epoch?(product, missing)
    end

    test "UTC lookup preserves the final ten nanoseconds before a leap second" do
      bytes = utc_epochs("2016 12 31 23 59 59.99999999", "2016 12 31 23 59 60.00000000", "2017  1  1  0  0  0.00000000")
      assert {:ok, product} = SP3.parse(bytes)

      for {second, index} <- [{59.99999999, 0}, {60, 1}] do
        assert {:ok, record} = SP3.state(product, "G01", index)
        assert {:ok, state} = SP3.position(product, "G01", {{2016, 12, 31}, {23, 59, second}})
        assert state.clock_s === record.clock_s
      end
    end

    test "UTC samples retain leap-second epochs and precise scalar nodes" do
      bytes = utc_epochs("2016 12 31 23 59 59.12345678", "2016 12 31 23 59 60.25000000", "2017  1  1  0  0  0.00000000")
      assert {:ok, product} = SP3.parse(bytes)
      assert {:ok, samples} = PreciseEphemeris.from_samples(SP3.precise_ephemeris_samples(product))
      assert {:ok, cached} = Interpolant.from_sp3(product)
      assert {:ok, bytes} = InterpolantArtifact.artifact_bytes(cached)
      assert {:ok, reopened} = InterpolantArtifact.open(bytes)
      # The record in the inserted second has the count of the same fraction after it.
      assert [node, leap, midnight | _] = SP3.epochs_j2000_seconds(product)
      assert leap == midnight + 0.25
      assert {:ok, civil} = SP3.position(product, "G01", {{2016, 12, 31}, {23, 59, 59.12345678}})
      expected_position = {civil.x_m, civil.y_m, civil.z_m}
      expected_clock = civil.clock_s

      for source <- [product, samples, cached, reopened] do
        assert {:ok,
                %StateBatch{positions_ecef_m: [^expected_position], clocks_s: [^expected_clock], statuses: [:valid]}} =
                 Interpolant.states_at_j2000_s(source, ["G01"], [node])
      end
    end

    test "source-scale scalar queries retain the same instant in parsed, cached and reopened products" do
      for scale <- ["UTC", "GLO"] do
        bytes =
          sp3c_eleven_epochs() |> String.replace("cc GPS", "cc #{scale}") |> String.replace("2020  6 24", "2016 12 31")

        assert {:ok, product} = SP3.parse(bytes)
        assert {:ok, cached} = Interpolant.from_sp3(product)
        assert {:ok, artifact_bytes} = InterpolantArtifact.artifact_bytes(cached)
        assert {:ok, artifact} = InterpolantArtifact.open(artifact_bytes)
        samples = SP3.precise_ephemeris_samples(product)
        assert {:ok, sample_source} = PreciseEphemeris.from_samples(samples)
        assert {:ok, sample_cache} = Interpolant.from_precise_ephemeris_samples(sample_source)
        assert {:ok, sample_bytes} = InterpolantArtifact.artifact_bytes(sample_cache)
        assert {:ok, sample_artifact} = InterpolantArtifact.open(sample_bytes)
        assert {:ok, record} = SP3.state(product, "G01", 1)
        assert {:ok, epoch} = Time.epoch_to_j2000_seconds(~N[2016-12-31 00:15:00])
        expected_position = {record.x_m, record.y_m, record.z_m}
        assert Enum.at(SP3.epochs_j2000_seconds(product), 1) === epoch / 1.0

        assert {:ok, %StateBatch{positions_ecef_m: [^expected_position], statuses: [:valid]}} =
                 SP3.interpolate(product, "G01", [epoch])

        requests = [{"G01", {3_546_000.0, 527_000.0, 5_231_000.0}, epoch}]

        for source <- [product, cached, artifact, sample_source, sample_cache, sample_artifact] do
          assert {:ok, %StateBatch{positions_ecef_m: [^expected_position], statuses: [:valid]}} =
                   Interpolant.states_at_j2000_s(source, ["G01"], [epoch])

          assert {:ok, [%{sat_pos_ecef_m: ^expected_position}]} =
                   Observables.predict_ranges(source, requests, light_time: false, sagnac: false)
        end
      end
    end

    test "interpolation on a distinct pre-leap grid epoch matches the civil query" do
      bytes = utc_epochs("2016 12 31 23 59 59.99999999", "2017  1  1  0  0  0.00000000", "2017  1  1  0  0  1.00000000")
      assert {:ok, product} = SP3.parse(bytes)
      [first, midnight | _] = SP3.civil_epochs_j2000_seconds(product)
      assert first < midnight
      assert {:ok, record} = SP3.state(product, "G01", 0)
      assert {:ok, civil} = SP3.position(product, "G01", {{2016, 12, 31}, {23, 59, 59.99999999}})
      assert {:ok, batch} = SP3.interpolate(product, "G01", [first], epoch_grid: :sp3_civil)
      assert batch.clocks_s === [record.clock_s]
      assert batch.positions_ecef_m === [{civil.x_m, civil.y_m, civil.z_m}]

      assert {:ok, cached} = Interpolant.from_sp3(product)
      assert {:ok, bytes} = InterpolantArtifact.artifact_bytes(cached)
      assert {:ok, reopened} = InterpolantArtifact.open(bytes)
      assert {:ok, whole} = ExactEpoch.from_civil(2016, 12, 31, 23, 59, 59.0)
      assert {:ok, exact} = ExactEpochQuery.checked_add_binary_seconds(ExactEpoch.query(whole), 59.99999999 - 59.0)

      for source <- [cached, reopened] do
        assert Interpolant.position_at_epoch_query(source, "G01", exact) === {:ok, civil}
        assert Interpolant.states_at_j2000_s(source, ["G01"], [first], epoch_grid: :sp3_civil) === {:ok, batch}

        assert {:ok, %StateBatch{clocks_s: [nil, clock], statuses: [:gap, :valid]}} =
                 Interpolant.states_at_j2000_s(source, ["G01", "G01"], [first - 1.0, first],
                   epoch_grid: :sp3_civil,
                   extrapolate: false
                 )

        assert clock === record.clock_s
      end
    end

    test "civil grid queries give the same states after reopening an interpolant" do
      for scale <- ["UTC", "GLO"] do
        bytes =
          sp3c_eleven_epochs() |> String.replace("cc GPS", "cc #{scale}") |> String.replace("2020  6 24", "2016 12 31")

        assert {:ok, product} = SP3.parse(bytes)
        assert {:ok, cached} = Interpolant.from_sp3(product)
        assert {:ok, artifact_bytes} = InterpolantArtifact.artifact_bytes(cached)
        assert {:ok, artifact} = InterpolantArtifact.open(artifact_bytes)
        [_, node, next | _] = SP3.civil_epochs_j2000_seconds(product)
        midpoint = (node + next) / 2
        assert {:ok, record} = SP3.state(product, "G01", 1)

        satellites = ["G01", "G01"]
        epochs = [node, midpoint]
        opts = [epoch_grid: :sp3_civil]
        assert {:ok, direct} = Interpolant.states_at_j2000_s(product, satellites, epochs, opts)
        assert {:ok, cached_batch} = Interpolant.states_at_j2000_s(cached, satellites, epochs, opts)
        assert {:ok, reopened_batch} = Interpolant.states_at_j2000_s(artifact, satellites, epochs, opts)
        assert direct === cached_batch
        assert direct === reopened_batch
        assert [{x, _, _}, _] = direct.positions_ecef_m
        assert x === record.x_m
        assert direct.statuses == [:valid, :valid]
      end
    end

    test "reopened SP3 stores include both fractional UTC endpoints without extrapolation" do
      assert {:ok, product} = SP3.parse(sp3c_fractional_utc_epochs("2000  1  1"))
      assert {:ok, cached} = Interpolant.from_sp3(product)
      assert {:ok, bytes} = InterpolantArtifact.artifact_bytes(cached)
      assert {:ok, reopened} = InterpolantArtifact.open(bytes)
      epochs = SP3.epochs_j2000_seconds(product)
      first = hd(epochs)
      last = List.last(epochs)
      # The core reads a time within 4e-11 s of a record as that of the record, since a split
      # Julian date rounds by as much.
      queries = [first - 1.0e-6, first, last, last + 1.0e-6]
      satellites = List.duplicate("G01", length(queries))

      assert {:ok, %StateBatch{statuses: [:gap, :valid, :valid, :gap]} = batch} =
               Interpolant.states_at_j2000_s(product, satellites, queries, extrapolate: false)

      for source <- [cached, reopened] do
        assert Interpolant.states_at_j2000_s(source, satellites, queries, extrapolate: false) === {:ok, batch}
      end
    end

    test "sample-backed SP3 sources preserve fractional endpoints without extrapolation across scales" do
      for scale <- ["UTC", "GPS", "GLO"] do
        bytes = String.replace(sp3c_fractional_utc_epochs("2000  1  1"), "cc UTC", "cc #{scale}")
        assert {:ok, product} = SP3.parse(bytes)
        samples = SP3.precise_ephemeris_samples(product)
        assert {:ok, sample_source} = PreciseEphemeris.from_samples(samples)
        assert {:ok, from_samples_interp} = Interpolant.from_samples(samples)
        assert {:ok, from_source_interp} = Interpolant.from_precise_ephemeris_samples(sample_source)

        epochs = SP3.epochs_j2000_seconds(product)
        first = hd(epochs)
        last = List.last(epochs)
        queries = [first - 1.0e-6, first, last, last + 1.0e-6]
        satellites = List.duplicate("G01", length(queries))

        assert {:ok, %StateBatch{statuses: [:gap, :valid, :valid, :gap]} = expected} =
                 Interpolant.states_at_j2000_s(product, satellites, queries, extrapolate: false)

        for source <- [sample_source, from_samples_interp, from_source_interp] do
          assert {:ok, batch} = Interpolant.states_at_j2000_s(source, satellites, queries, extrapolate: false)
          assert batch.statuses == [:gap, :valid, :valid, :gap]
          assert batch.positions_ecef_m === expected.positions_ecef_m
          assert batch.clocks_s === expected.clocks_s
        end
      end
    end

    test "reopened UTC nanosecond sample stores keep exact nanosecond endpoints without extrapolation" do
      samples =
        for i <- 0..10 do
          %PreciseEphemerisSample{
            sat: "G01",
            epoch: %{time_scale: "UTC", nanos_since_j2000: i * 1_000_000_000 + 123_456_784},
            position_ecef_m: {15_000_000.0 + i * 100.0, -20_000_000.0, 5_000_000.0},
            clock_s: 1.0e-4 + i * 1.0e-9
          }
        end

      assert {:ok, cached} = Interpolant.from_samples(samples)
      assert {:ok, bytes} = InterpolantArtifact.artifact_bytes(cached)
      assert {:ok, reopened} = InterpolantArtifact.open(bytes)

      first = 0.123_456_784
      last = 10.123_456_784
      queries = [0.123_456_782, first, last, 10.123_456_786]
      satellites = List.duplicate("G01", length(queries))

      assert {:ok, %StateBatch{statuses: [:gap, :valid, :valid, :gap]} = expected} =
               Interpolant.states_at_j2000_s(cached, satellites, queries, extrapolate: false)

      assert {:ok, actual} = Interpolant.states_at_j2000_s(reopened, satellites, queries, extrapolate: false)
      assert actual.statuses == [:gap, :valid, :valid, :gap]
      assert actual.positions_ecef_m === expected.positions_ecef_m
      assert actual.clocks_s === expected.clocks_s
    end

    test "reopened SP3 stores retain a distinct fractional civil-grid node before 1960" do
      assert {:ok, product} = SP3.parse(sp3c_fractional_utc_epochs("1959 12 31"))
      assert {:ok, cached} = Interpolant.from_sp3(product)
      assert {:ok, bytes} = InterpolantArtifact.artifact_bytes(cached)
      assert {:ok, reopened} = InterpolantArtifact.open(bytes)
      [first, second | _] = SP3.civil_epochs_j2000_seconds(product)
      assert first < second
      assert {:ok, record} = SP3.state(product, "G01", 0)

      for extrapolate <- [true, false] do
        opts = [epoch_grid: :sp3_civil, extrapolate: extrapolate]

        assert {:ok, %StateBatch{positions_ecef_m: [{x, _, _}], clocks_s: [clock], statuses: [:valid]} = batch} =
                 Interpolant.states_at_j2000_s(product, ["G01"], [first], opts)

        assert x === record.x_m
        assert clock === record.clock_s

        for source <- [cached, reopened] do
          assert Interpolant.states_at_j2000_s(source, ["G01"], [first], opts) === {:ok, batch}
        end
      end
    end

    test "reopened UTC artifacts distinguish the start of a leap second from midnight" do
      bytes = utc_epochs("2016 12 31 23 59 60.00000000", "2016 12 31 23 59 60.25000000", "2017  1  1  0  0  0.00000000")
      assert {:ok, product} = SP3.parse(bytes)
      assert {:ok, cached} = Interpolant.from_sp3(product)
      assert {:ok, artifact_bytes} = InterpolantArtifact.artifact_bytes(product)
      assert {:ok, artifact} = InterpolantArtifact.open(artifact_bytes)
      epochs = Enum.take(SP3.civil_epochs_j2000_seconds(product), 3)
      satellites = ["G01", "G01", "G01"]
      opts = [epoch_grid: :sp3_civil]

      clocks =
        for index <- 0..2 do
          assert {:ok, record} = SP3.state(product, "G01", index)
          record.clock_s
        end

      assert {:ok, %StateBatch{clocks_s: ^clocks} = direct} =
               Interpolant.states_at_j2000_s(product, satellites, epochs, opts)

      assert Interpolant.states_at_j2000_s(cached, satellites, epochs, opts) === {:ok, direct}
      assert Interpolant.states_at_j2000_s(artifact, satellites, epochs, opts) === {:ok, direct}
    end

    test "GLO grid and civil queries place the 2017 leap second before 03:00" do
      bytes =
        glo_leap_epochs("2017  1  1  2 59 60.00000000", "2017  1  1  2 59 60.25000000", "2017  1  1  3  0  0.00000000")

      assert {:ok, product} = SP3.parse(bytes)
      [leap, quarter, boundary | _] = SP3.civil_epochs_j2000_seconds(product)
      assert leap < quarter and quarter < boundary
      assert [^boundary, fraction, ^boundary | _] = SP3.epochs_j2000_seconds(product)
      assert fraction == boundary + 0.25
      assert {:ok, batch} = SP3.interpolate(product, "G01", [leap, quarter, boundary], epoch_grid: :sp3_civil)

      labels = [{{2017, 1, 1}, {2, 59, 60.0}}, {{2017, 1, 1}, {2, 59, 60.25}}, ~N[2017-01-01 03:00:00]]

      for {label, index} <- Enum.with_index(labels) do
        assert SP3.covers_epoch?(product, label)
        assert {:ok, record} = SP3.state(product, "G01", index)
        assert {:ok, queried} = SP3.position(product, "G01", label)
        assert queried.clock_s === record.clock_s
        assert Enum.at(batch.clocks_s, index) === record.clock_s
      end

      pair =
        bytes
        |> String.replace(~r/^\*  2017.*60\.00000000\nPG01.*\n/m, "")
        |> String.split("*  2017  1  1  3 45")
        |> hd()

      assert {:ok, short} = SP3.parse(pair <> "EOF\n")
      assert %{start_j2000_s: ^fraction, end_j2000_s: ^boundary} = SP3.coverage(short)
      refute SP3.covers_epoch?(short, hd(labels))
      assert SP3.covers_epoch?(short, Enum.at(labels, 1))
      assert SP3.covers_epoch?(short, List.last(labels))
      assert {:error, :invalid_epoch} = SP3.position(product, "G01", {{2016, 12, 31}, {23, 59, 60}}, extrapolate: true)
    end

    test "coverage retains picoseconds at the end of a GPS day" do
      bytes = String.replace(sp3c_eleven_epochs(), "2020  6 24  2 30  0.00000000", "2020  6 24 23 59 59.00000000")
      assert {:ok, product} = SP3.parse(bytes)
      assert SP3.covers_epoch?(product, {{2020, 6, 24}, {23, 59, 59.0}})
      epoch = {{2020, 6, 24}, {23, 59, 59.000000000005}}
      refute SP3.covers_epoch?(product, epoch)
      assert {:error, :outside_coverage} = SP3.position(product, "G01", epoch)
      assert {:ok, _} = SP3.position(product, "G01", epoch, extrapolate: true)
    end

    test "GLO civil queries share historical UTC minute bounds" do
      bytes =
        glo_leap_epochs("1961  8  1  2 59 59.94000000", "1961  8  1  3  0  0.00000000", "1961  8  1  3  0  1.00000000")

      assert {:ok, product} = SP3.parse(bytes)
      assert SP3.covers_epoch?(product, {{1961, 8, 1}, {2, 59, 59.94}})
      epoch = {{1961, 8, 1}, {2, 59, 59.97}}
      refute SP3.covers_epoch?(product, epoch)
      assert {:error, :invalid_epoch} = SP3.position(product, "G01", epoch, extrapolate: true)

      assert {:ok, cached} = Interpolant.from_sp3(product)
      assert {:ok, bytes} = InterpolantArtifact.artifact_bytes(cached)
      assert {:ok, reopened} = InterpolantArtifact.open(bytes)
      [first | _] = SP3.civil_epochs_j2000_seconds(product)
      opts = [epoch_grid: :sp3_civil, extrapolate: false]

      assert {:ok, %StateBatch{statuses: [:valid]} = batch} =
               Interpolant.states_at_j2000_s(product, ["G01"], [first], opts)

      for source <- [cached, reopened] do
        assert Interpolant.states_at_j2000_s(source, ["G01"], [first], opts) === {:ok, batch}
      end
    end

    test "ordinary UTC grid entries agree with the declared epoch and batch interpolation" do
      assert {:ok, product} = SP3.parse(String.replace(sp3c_eleven_epochs(), "cc GPS", "cc UTC"))
      [first | _] = SP3.epochs_j2000_seconds(product)
      assert first === SP3.declared_start_j2000_seconds(product)
      assert {:ok, record} = SP3.state(product, "G01", 0)
      assert {:ok, batch} = SP3.interpolate(product, "G01", [first])
      assert batch.clocks_s === [record.clock_s]
    end

    test "UTC node order and coverage include the fractional leap interval" do
      bytes = utc_epochs("2016 12 31 23 59 60.00000000", "2016 12 31 23 59 60.25000000", "2017  1  1  0  0  0.00000000")
      assert {:ok, product} = SP3.parse(bytes)
      [leap, quarter, midnight | _] = SP3.civil_epochs_j2000_seconds(product)
      assert leap < quarter and quarter < midnight
      assert {:ok, next_day} = Time.epoch_to_j2000_seconds(~N[2017-01-01 00:00:00])
      assert midnight == next_day
      assert {:ok, batch} = SP3.interpolate(product, "G01", [leap, quarter, midnight], epoch_grid: :sp3_civil)

      for {clock, index} <- Enum.with_index(batch.clocks_s) do
        assert {:ok, record} = SP3.state(product, "G01", index)
        assert clock === record.clock_s
      end

      pair =
        bytes
        |> String.replace(~r/^\*  2016.*60\.00000000\nPG01.*\n/m, "")
        |> String.split("*  2017  1  1  0 45")
        |> hd()

      assert {:ok, short} = SP3.parse(pair <> "EOF\n")
      assert [^quarter, ^midnight] = SP3.civil_epochs_j2000_seconds(short)
      assert %{start_j2000_s: start, end_j2000_s: ^midnight} = SP3.coverage(short)
      assert start == midnight + 0.25
    end

    test "batch interpolation marks epochs outside coverage as gaps unless extrapolation is requested", %{sp3: sp3} do
      %{start_j2000_s: first, end_j2000_s: last} = SP3.coverage(sp3)
      epochs = [first - 1.0, first, last, last + 1.0]
      assert {:ok, batch} = SP3.interpolate(sp3, "G01", epochs)
      assert batch.statuses == [:gap, :valid, :valid, :gap]
      assert batch.results == [{:error, :epoch_out_of_range}, :ok, :ok, {:error, :epoch_out_of_range}]
      assert {:ok, extrapolated} = SP3.interpolate(sp3, "G01", epochs, extrapolate: true)
      assert extrapolated.statuses == [:valid, :valid, :valid, :valid]
    end

    test "coverage compares both parts at sub-microsecond boundaries in every time system" do
      for scale <- ~w(GPS GAL BDT QZS IRN TAI GLO UTC) do
        assert {:ok, product} = SP3.parse(String.replace(sp3c_eleven_epochs(), "cc GPS", "cc " <> scale))

        for epoch <- [{{2020, 6, 23}, {23, 59, 59.99999999}}, {{2020, 6, 24}, {2, 30, 0.00000001}}] do
          refute SP3.covers_epoch?(product, epoch)
          assert {:error, :outside_coverage} = SP3.position(product, "G01", epoch)
          assert {:ok, _} = SP3.position(product, "G01", epoch, extrapolate: true)
        end
      end
    end

    test "accepts an erlang datetime tuple", %{sp3: sp3} do
      assert {:ok, state} = SP3.position(sp3, "G01", {{2020, 6, 24}, {0, 0, 0}})
      assert_in_delta state.x_m, 15_000_000.0, 1.0e-3
    end

    test "errors for an unknown satellite", %{sp3: sp3} do
      assert {:error, _reason} = SP3.position(sp3, "G31", ~N[2020-06-24 00:00:00])
    end

    test "errors for a malformed satellite token", %{sp3: sp3} do
      assert {:error, {:bad_sat_id, _}} = SP3.position(sp3, "GXX", ~N[2020-06-24 00:00:00])
    end

    test "rejects out-of-coverage epochs unless extrapolation is explicit", %{sp3: sp3} do
      epoch = ~N[2020-06-24 02:35:00]

      assert {:error, :outside_coverage} = SP3.position(sp3, "G01", epoch)
      assert {:ok, %SP3.State{}} = SP3.position(sp3, "G01", epoch, extrapolate: true)
    end
  end

  describe "exact parsed node accessors" do
    setup do
      {:ok, sp3} = SP3.parse(@sp3c)
      {:ok, sp3: sp3}
    end

    test "exposes the parsed epoch count and J2000 node axis", %{sp3: sp3} do
      {:ok, start_s} = Time.epoch_to_j2000_seconds(~N[2020-06-24 00:00:00])

      assert SP3.epoch_count(sp3) == 2
      assert SP3.epochs_j2000_seconds(sp3) == [start_s / 1.0, start_s / 1.0 + 900.0]
      assert SP3.satellites(sp3) == SP3.satellite_ids(sp3)
    end

    test "Python-style SP3 aliases serialize and interpolate through core paths", %{sp3: sp3} do
      {:ok, start_s} = Time.epoch_to_j2000_seconds(~N[2020-06-24 00:00:00])

      assert {:ok, text} = SP3.to_sp3_string(sp3)
      assert {:ok, reparsed} = SP3.parse(text)
      assert SP3.satellite_ids(reparsed) == SP3.satellite_ids(sp3)

      {:ok, eleven} = SP3.parse(sp3c_eleven_epochs())
      assert {:ok, batch} = SP3.interpolate(eleven, "G01", [start_s / 1.0])

      assert {:ok, %{position_ecef_m: {x_m, y_m, z_m}, clock_s: clock_s}} =
               StateBatch.element(batch, 0)

      assert_in_delta x_m, 15_000_000.0, 1.0e-3
      assert_in_delta y_m, -20_000_000.0, 1.0e-3
      assert_in_delta z_m, 5_000_000.0, 1.0e-3
      assert_in_delta clock_s, 123.456789e-6, 1.0e-15
    end

    test "returns an exact parsed state without interpolation", %{sp3: sp3} do
      assert {:ok, state} = SP3.state(sp3, "G02", 0)

      assert %SP3.State{} = state
      assert_in_delta state.x_m, -1_234_567.89, 1.0e-6
      assert_in_delta state.y_m, 2_345_678.901, 1.0e-6
      assert_in_delta state.z_m, -3_456_789.012, 1.0e-6
      assert state.clock_s == nil
      assert state.velocity_m_s == nil
      assert state.clock_rate_s_s == nil
      refute state.clock_event
      refute state.clock_predicted
      refute state.maneuver
      refute state.orbit_predicted
    end

    test "returns all exact records present at one epoch", %{sp3: sp3} do
      assert {:ok, [{"G01", state}]} = SP3.states_at(sp3, 1)
      assert_in_delta state.x_m, 15_100_000.0, 1.0e-6
      assert_in_delta state.clock_s, -987.654321e-6, 1.0e-15
    end

    test "does not fabricate missing SP3 orbit sentinel records", %{sp3: sp3} do
      assert {:error, {:unknown_satellite, "G02"}} = SP3.state(sp3, "G02", 1)
      assert {:error, :epoch_out_of_range} = SP3.state(sp3, "G01", 99)
      assert {:error, :epoch_out_of_range} = SP3.states_at(sp3, 99)
    end

    test "decodes velocity records and SP3 status flags" do
      {:ok, sp3} = SP3.parse(sp3d_velocity_fixture())

      assert SP3.epoch_count(sp3) == 1
      assert {:ok, state} = SP3.state(sp3, "G05", 0)

      assert_in_delta state.x_m, 10_000_000.0, 1.0e-6
      assert_in_delta state.clock_s, 10.0e-6, 1.0e-15
      assert state.velocity_m_s == {1_000.0, -2_000.0, 3_000.0}
      assert state.clock_rate_s_s == 1.0e-10
      assert state.clock_event
      assert state.clock_predicted
      assert state.maneuver
      assert state.orbit_predicted
    end

    test "reports the observed-through boundary from per-record prediction flags" do
      observed_record =
        "PG01  15100.000000 -20100.000000   5100.000000   -987.654321"

      predicted_record = observed_record <> String.duplicate(" ", 19) <> "P"
      {:ok, sp3} = SP3.parse(String.replace(@sp3c, observed_record, predicted_record))

      summary = SP3.prediction_summary(sp3)
      assert [first, second] = summary.epochs
      assert first.observed
      refute second.observed
      assert second.orbit_predicted_satellites == ["G01"]
      assert second.clock_predicted_satellites == []

      assert summary.observed_through == %{
               jd_whole: first.jd_whole,
               jd_fraction: first.jd_fraction
             }
    end

    test "reports a fully observed final product through its last epoch", %{sp3: sp3} do
      summary = SP3.prediction_summary(sp3)
      assert Enum.all?(summary.epochs, & &1.observed)
      last = List.last(summary.epochs)

      assert summary.observed_through == %{
               jd_whole: last.jd_whole,
               jd_fraction: last.jd_fraction
             }
    end
  end

  describe "precise_ephemeris_samples/1" do
    test "omits a record whose position carries the SP3 text sentinel" do
      record = "PG01  15000.000000 -20000.000000   5000.000000    123.456789"
      sentinel = "PG01 999999.999999 -20000.000000   5000.000000    123.456789"
      {:ok, product} = SP3.parse(@sp3c)
      {:ok, flagged} = SP3.parse(String.replace(@sp3c, record, sentinel))

      samples = SP3.precise_ephemeris_samples(product)
      [first_epoch, second_epoch] = Enum.uniq(Enum.map(samples, & &1.epoch))

      assert Enum.map(samples, &{&1.sat, &1.epoch}) == [
               {"G01", first_epoch},
               {"G02", first_epoch},
               {"G01", second_epoch}
             ]

      assert SP3.precise_ephemeris_samples(flagged) == tl(samples)
    end
  end
end

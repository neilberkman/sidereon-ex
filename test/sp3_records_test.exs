defmodule Sidereon.GNSS.SP3RecordsTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.EphemerisSource.Function
  alias Sidereon.GNSS.EphemerisSource.ReferenceState
  alias Sidereon.GNSS.PreciseEphemeris
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.PreciseEphemeris.InterpolantArtifact
  alias Sidereon.GNSS.PreciseEphemeris.PreciseInterpolantArtifact
  alias Sidereon.GNSS.PreciseEphemerisAccuracySample
  alias Sidereon.GNSS.PreciseEphemerisSample
  alias Sidereon.GNSS.PreciseEphemerisStateSample
  alias Sidereon.GNSS.SP3
  alias Sidereon.Iers2010EarthOrientationProvider.EarthOrientationHandle
  alias Sidereon.OrbitDetermination

  @day Path.join(__DIR__, "fixtures/sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3")

  # Three satellites named, the last one a low Earth orbiter; five epochs 900 s apart.
  # G01 has a position at every epoch. G02 has a clock alone at the third and nothing at the
  # fourth.
  defp product do
    header = [
      "#dV2020  6 24  0  0  0.00000000       5 ORBIT IGS14 FIT  TST",
      "## 2111 259200.00000000   900.00000000 59024 0.0000000000000",
      "+    3   G01G02L01  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
      "++         7  9  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
      "%c M  cc GPS ccc cccc cccc cccc cccc ccccc ccccc ccccc ccccc",
      "%c cc cc ccc ccc cccc cccc cccc cccc ccccc ccccc ccccc ccccc",
      "%f  1.2500000  1.025000000  0.00000000000  0.000000000000000",
      "%f  0.0000000  0.000000000  0.00000000000  0.000000000000000",
      "%i    0    0    0    0      0      0      0      0         0",
      "%i    0    0    0    0      0      0      0      0         0",
      "/* FIRST LINE",
      "/* SECOND LINE"
    ]

    records =
      Enum.flat_map(0..4, fn index ->
        minutes = index * 15
        clock = :io_lib.format("~2w ~2w  0.00000000", [div(minutes, 60), rem(minutes, 60)])

        ["*  2020  6 24 #{clock}"] ++
          record("G01", [15_000.0 + index, -20_000.0, 5_000.0], 10.0 + index) ++
          second_satellite(index) ++ record("L01", [6_000.0, 3_000.0, 2_000.0], 1.0)
      end)

    Enum.join(header ++ records ++ ["EOF", ""], "\n")
  end

  defp second_satellite(2), do: record("G02", [0.0, 0.0, 0.0], 77.5, String.duplicate(" ", 14) <> "EP")
  defp second_satellite(3), do: record("G02", [0.0, 0.0, 0.0], 999_999.999999)
  defp second_satellite(index), do: record("G02", [-15_000.0 - index, 20_000.0, 5_000.0], 20.0)

  defp record(satellite, position, clock, flags \\ "") do
    [
      "P#{satellite}#{Enum.map_join(position, &fixed/1)}#{fixed(clock)}#{flags}",
      "V#{satellite}#{fixed(1_000.0)}#{fixed(-2_000.0)}#{fixed(3_000.0)}#{fixed(2.0)}"
    ]
  end

  defp fixed(value), do: ~c"~14.6f" |> :io_lib.format([value]) |> IO.iodata_to_binary()

  defp bits(value) when is_float(value), do: <<value::float>>
  defp bits(value) when is_tuple(value), do: value |> Tuple.to_list() |> Enum.map(&bits/1)

  setup_all do
    {:ok, product} = SP3.parse(product())
    {:ok, day: SP3.load!(@day), product: product}
  end

  describe "the header" do
    test "has every descriptor of the file", %{product: product} do
      assert SP3.header(product) == %SP3.Header{
               version: :d,
               data_type: :velocity,
               num_epochs: 5,
               data_used: "ORBIT",
               coordinate_system: "IGS14",
               orbit_type: "FIT",
               agency: "TST",
               gnss_week: 2111,
               seconds_of_week: 259_200.0,
               epoch_interval_s: 900.0,
               mjd: 59_024,
               mjd_fraction: 0.0,
               file_type: "M",
               time_system: "GPS",
               time_scale: "GPST",
               pos_vel_base: 1.25,
               clock_rate_base: 1.025,
               satellites: ["G01", "G02"],
               satellite_accuracy_codes: [7, 9]
             }
    end

    test "leaves blank descriptors nil and keeps the label of the time system" do
      text =
        product()
        |> String.replace(" ORBIT IGS14", "       IGS14")
        |> String.replace("%c M  cc GPS", "%c    cc IRN")
        |> String.replace("%f  1.2500000  1.025000000", "%f                        ")

      assert {:ok, product} = SP3.parse(text)

      assert %{
               data_used: nil,
               file_type: nil,
               pos_vel_base: nil,
               clock_rate_base: nil,
               time_system: "IRN",
               time_scale: "GPST"
             } = SP3.header(product)
    end

    test "comes with the comments and the number of entries left out", %{product: product, day: day} do
      assert SP3.comments(product) == ["FIRST LINE", "SECOND LINE"]
      # The name of L01, its position and velocity record at each of five epochs, and the
      # velocity of G02 at the epoch where it has neither a position nor a clock.
      assert SP3.skipped_records(product) == 12
      assert SP3.skipped_records(day) == 0
    end
  end

  describe "a record with a clock and without a position" do
    test "is in the clock records and in no state", %{product: product} do
      assert {:error, {:unknown_satellite, "G02"}} = SP3.state(product, "G02", 2)
      assert {:ok, record} = SP3.clock_record(product, "G02", 2)

      assert %SP3.ClockRecord{
               clock_us: 77.5,
               velocity_m_s: {100.0, -200.0, 300.0},
               clock_rate_raw: 2.0,
               clock_event: true,
               clock_predicted: true,
               maneuver: false,
               orbit_predicted: false
             } = record

      assert_in_delta record.clock_s, 77.5e-6, 1.0e-18
      assert_in_delta record.clock_rate_s_s, 2.0e-10, 1.0e-24
      assert SP3.clock_records_at(product, 2) == {:ok, [{"G02", record}]}
      assert SP3.clock_records_at(product, 0) == {:ok, []}
    end

    test "is refused for a satellite with a position, without a record and past the end", %{product: product} do
      assert SP3.clock_record(product, "G01", 2) == {:error, {:unknown_satellite, "G01"}}
      assert SP3.clock_record(product, "G02", 3) == {:error, {:unknown_satellite, "G02"}}
      assert SP3.clock_record(product, "G02", 5) == {:error, :epoch_out_of_range}
      assert SP3.clock_records_at(product, 5) == {:error, :epoch_out_of_range}
      assert SP3.clock_record(product, "G02", -1) == {:error, {:bad_epoch_index, -1}}
      assert SP3.clock_records_at(product, 1.0) == {:error, {:bad_epoch_index, 1.0}}
      assert SP3.clock_record(product, :g02, 2) == {:error, {:bad_sat_id, :g02}}
    end
  end

  describe "the coverage of a satellite" do
    test "has its runs of epochs and its gaps", %{product: product} do
      assert %{grid: grid, satellites: [first, second]} = SP3.satellite_coverage(product)
      assert grid == %{interval_s: 900.0, agrees_with_header: true, out_of_order: [], unplaced: []}

      assert %{satellite: "G01", declared: true, positions: %{complete?: true, epochs: 5, gaps: []}} = first
      assert [%{first_index: 0, last_index: 4, epochs: 5} = span] = first.positions.spans
      assert {first.positions.first_epoch, first.positions.last_epoch} == {span.first_epoch, span.last_epoch}
      [start | _rest] = SP3.precise_ephemeris_samples(product)
      assert span.first_epoch == start.epoch

      assert %{satellite: "G02", positions: positions, clocks: clocks} = second
      assert %{complete?: false, epochs: 3} = positions
      assert positions.gaps == [%{after_index: 1, before_index: 4, missing_epochs: 2}]
      assert Enum.map(positions.spans, &{&1.first_index, &1.last_index, &1.epochs}) == [{0, 1, 2}, {4, 4, 1}]
      assert clocks.epochs == 4
      assert clocks.gaps == [%{after_index: 2, before_index: 4, missing_epochs: 1}]
    end

    test "says that the header states another interval" do
      {:ok, product} = SP3.parse(String.replace(product(), "   900.00000000 59024", "   300.00000000 59024"))

      assert %{grid: %{interval_s: 900.0, agrees_with_header: false}} = SP3.satellite_coverage(product)
    end

    test "of a satellite without a record is one gap" do
      {:ok, product} = SP3.parse(String.replace(product(), "G01G02L01", "G01G02G09"))
      assert %{satellite: "G09", positions: positions} = List.last(SP3.satellite_coverage(product).satellites)

      assert %{complete?: false, epochs: 0, spans: [], first_epoch: nil, last_epoch: nil} = positions
      assert positions.gaps == [%{after_index: nil, before_index: nil, missing_epochs: 5}]
    end
  end

  describe "a product without epochs" do
    test "comes from a merge restricted to a system that no input has", %{product: product} do
      assert {:ok, empty, _report} = SP3.merge([product], systems: [:galileo])
      assert SP3.epoch_count(empty) == 0
      assert SP3.epochs_j2000_seconds(empty) == []
      assert SP3.satellites(empty) == []
      assert SP3.coverage(empty) == %{start_j2000_s: nil, end_j2000_s: nil, time_scale: "GPST"}
      assert SP3.satellite_coverage(empty).satellites == []
      assert {:error, _no_records} = SP3.position(empty, "E01", ~N[2020-06-24 00:00:00])

      assert {:ok, text} = SP3.to_sp3_string(empty)
      assert {:ok, read} = SP3.parse(text)
      assert SP3.epoch_count(read) == 0
    end
  end

  describe "compare_position_series/4" do
    setup %{day: day} do
      [start | _rest] = epochs = SP3.epochs_j2000_seconds(day)
      times = [start + 450.0, Enum.at(epochs, 20), Enum.at(epochs, 40) + 123.0]
      {:ok, batch} = Interpolant.states_at_j2000_s(day, List.duplicate("G05", 3), times)
      {:ok, times: times, positions: batch.positions_ecef_m, clocks: batch.clocks_s}
    end

    test "is zero against the source's own states", context do
      reference = Enum.zip_with([context.times, context.positions, context.clocks], &reference/1)
      assert {:ok, comparison} = EphemerisSource.compare_position_series(context.day, "G05", reference)

      assert %{max_position_norm_m: +0.0, rms_position_norm_m: +0.0, max_abs_clock_diff_s: +0.0} = comparison
      assert Enum.map(comparison.per_epoch, & &1.query_j2000_s) == context.times
      assert Enum.map(comparison.per_epoch, &bits(&1.interpolated_position_m)) == Enum.map(context.positions, &bits/1)
    end

    test "gives source minus reference, and no clock difference without a clock", context do
      [{x, y, z} | _rest] = context.positions
      [t | _rest] = context.times
      reference = [%ReferenceState{query_j2000_s: t, position_ecef_m: {x - 3.0, y + 4.0, z}}]

      assert {:ok, %{per_epoch: [row], max_abs_clock_diff_s: nil} = comparison} =
               EphemerisSource.compare_position_series(context.day, "G05", reference)

      assert {dx, dy, +0.0} = row.position_diff_m
      assert_in_delta dx, 3.0, 1.0e-8
      assert_in_delta dy, -4.0, 1.0e-8
      assert_in_delta row.position_norm_m, 5.0, 1.0e-8
      assert %{reference_clock_s: nil, clock_diff_s: nil} = row
      assert is_float(row.interpolated_clock_s)
      assert comparison.max_position_norm_m == row.position_norm_m
    end

    test "takes a function of the caller, and its failure comes through", context do
      reference = Enum.zip_with([context.times, context.positions, context.clocks], &reference/1)

      {:ok, source} =
        Function.new(fn "G05", t, remainder ->
          %{position_m: {t + remainder, 0.0, 0.0}, clock_s: nil}
        end)

      assert {:ok, %{per_epoch: rows, max_abs_clock_diff_s: nil}} =
               EphemerisSource.compare_position_series(source, "G05", reference)

      assert Enum.map(rows, &elem(&1.interpolated_position_m, 0)) == context.times

      {:ok, broken} = Function.new(fn _satellite, _t, _remainder -> raise "no orbit" end)

      assert_raise RuntimeError, "no orbit", fn ->
        EphemerisSource.compare_position_series(broken, "G05", reference)
      end
    end

    test "refuses what it cannot compare", %{day: day, times: [t | _rest]} do
      compare = &EphemerisSource.compare_position_series(day, &1, &2, &3)
      state = %ReferenceState{query_j2000_s: t, position_ecef_m: {1.0, 2.0, 3.0}}
      before = %{state | query_j2000_s: t - 1_000.0}

      assert compare.("G05", [], []) == {:error, :empty_reference}
      assert compare.("G05", [state], step_s: 1.0) == {:error, {:invalid_option, :step_s}}
      assert compare.("G05", :all, []) == {:error, :invalid_reference}
      assert compare.("G05", [Map.from_struct(state)], []) == {:error, :invalid_reference}
      assert compare.("G05", [%{state | query_j2000_s: :nan}], []) == {:error, {:invalid_field, :query_j2000_s}}

      assert compare.("G05", [%{state | position_ecef_m: {1.0, 2.0}}], []) ==
               {:error, {:invalid_field, :position_ecef_m}}

      assert compare.("G05", [%{state | clock_s: "0"}], []) == {:error, {:invalid_field, :clock_s}}
      assert compare.("G99", [state], []) == {:error, {:unknown_satellite, "G99"}}
      assert compare.("G05", [state, before], []) == {:error, :epoch_out_of_range}
      assert {:ok, _comparison} = compare.("G05", [state, before], extrapolate: true)
      assert EphemerisSource.compare_position_series(:sp3, "G05", [state]) == {:error, :invalid_source}
    end

    defp reference([t, position, clock]),
      do: %ReferenceState{query_j2000_s: t, position_ecef_m: position, clock_s: clock}
  end

  describe "check_sample_continuity/2" do
    test "gives the report of the product the samples come from", %{day: day} do
      samples = SP3.precise_ephemeris_samples(day)

      for opts <- [[], [orbit_class: nil, residual_tolerance_m: 0.05], [max_speed_m_s: 10.0]] do
        assert SP3.check_sample_continuity(samples, opts) == SP3.check_continuity(day, opts)
      end

      assert {:ok, report} = SP3.check_sample_continuity(Enum.reverse(samples))
      assert {:ok, ^report} = SP3.check_continuity(day)
    end

    test "names the sample that was moved", %{day: day} do
      samples = day |> SP3.precise_ephemeris_samples() |> Enum.filter(&(&1.sat == "G05"))
      moved = List.update_at(samples, 40, &Map.update!(&1, :position_ecef_m, fn {x, y, z} -> {x + 50.0, y, z} end))

      assert {:ok, %{attested?: false, defects: defects}} =
               SP3.check_sample_continuity(moved, residual_tolerance_m: 10.0)

      epoch = Enum.at(SP3.epochs_j2000_seconds(day), 40)
      assert Enum.any?(defects, &(&1.kind == :hold_out_residual and &1.epoch_j2000_s == epoch))
    end

    test "refuses an empty list, two time scales, unknown options and other values", %{product: product} do
      [first | rest] = samples = SP3.precise_ephemeris_samples(product)
      assert SP3.check_sample_continuity([]) == {:error, :empty}
      assert SP3.check_sample_continuity(:samples) == {:error, :bad_sample}
      assert SP3.check_sample_continuity([:sample]) == {:error, :bad_sample}

      mixed = [put_in(first.epoch.time_scale, "GST") | rest]
      assert SP3.check_sample_continuity(mixed) == {:error, :mixed_timescale}
      assert SP3.check_sample_continuity(samples, speed: 1.0) == {:error, {:invalid_option, :speed}}
    end
  end

  describe "the records in an artifact" do
    test "are those of the product", %{product: product} do
      {:ok, bytes} = SP3.precise_interpolant_artifact_bytes(product)
      {:ok, artifact} = InterpolantArtifact.open(bytes)
      samples = SP3.precise_ephemeris_samples(product)

      assert {:ok, epochs} = InterpolantArtifact.product_epochs(artifact)
      assert epochs == samples |> Enum.map(& &1.epoch) |> Enum.uniq()
      assert PreciseInterpolantArtifact.product_epochs(artifact) == {:ok, epochs}

      assert {:ok, records} = InterpolantArtifact.product_records(artifact, "G02")
      assert PreciseInterpolantArtifact.product_records(artifact, "G02") == {:ok, records}
      assert Enum.map(records, & &1.epoch_index) == [0, 1, 2, 4]
      assert %{position_ecef_m: nil, clock_event: true, clock_s: clock_s} = Enum.at(records, 2)
      assert {:ok, %{clock_s: ^clock_s}} = SP3.clock_record(product, "G02", 2)

      for %{epoch_index: index, position_ecef_m: {x, y, z}, clock_s: clock_s} <- records do
        assert {:ok, %{x_m: ^x, y_m: ^y, z_m: ^z, clock_s: ^clock_s}} = SP3.state(product, "G02", index)
      end
    end

    test "are refused for a satellite and for a store without them", %{product: product} do
      {:ok, bytes} = SP3.precise_interpolant_artifact_bytes(product)
      {:ok, artifact} = InterpolantArtifact.open(bytes)
      assert InterpolantArtifact.product_records(artifact, "G09") == {:error, {:unknown_satellite, "G09"}}
      assert {:error, _reason} = InterpolantArtifact.product_records(artifact, "nothing")

      {:ok, old} =
        InterpolantArtifact.from_path(Path.join(__DIR__, "fixtures/sp3/store_v2/g01_quadratic_clock_v2.store"))

      assert InterpolantArtifact.product_epochs(old) == {:error, {:no_product_epochs, 2}}
      [satellite | _rest] = InterpolantArtifact.satellites(old)
      assert InterpolantArtifact.product_records(old, satellite) == {:error, {:no_product_epochs, 2}}
    end

    @tag :tmp_dir
    test "are read from the file only with a stated checksum", %{product: product, tmp_dir: folder} do
      {:ok, bytes} = SP3.precise_interpolant_artifact_bytes(product)
      path = Path.join(folder, "product.bin")
      File.write!(path, bytes)
      {:ok, checksum} = InterpolantArtifact.checksum64(bytes)

      {:ok, mapped} = InterpolantArtifact.from_path_attested(path, checksum)
      {:ok, copied} = InterpolantArtifact.from_path(path)
      assert InterpolantArtifact.memory_mapped?(mapped)
      assert PreciseInterpolantArtifact.memory_mapped?(mapped)
      refute InterpolantArtifact.memory_mapped?(copied)
      assert InterpolantArtifact.product_records(mapped, "G01") == InterpolantArtifact.product_records(copied, "G01")
    end
  end

  describe "precise_ephemeris_positioning_accuracy_samples/1" do
    test "give a source of samples the variances of the product", %{day: day} do
      samples = SP3.precise_ephemeris_samples(day)
      accuracy = SP3.precise_ephemeris_positioning_accuracy_samples(day)
      assert Enum.map(accuracy, &{&1.sat, &1.epoch}) == Enum.map(samples, &{&1.sat, &1.epoch})

      {:ok, source} = PreciseEphemeris.from_samples_with_accuracy(samples, accuracy)
      t = Enum.at(SP3.epochs_j2000_seconds(day), 30) + 100.0

      for satellite <- ["G05", "E01", "R01"] do
        assert {:ok, variance} = EphemerisSource.ephemeris_variance_m2(day, satellite, t)
        assert variance > 0.0
        assert {:ok, ^variance} = EphemerisSource.ephemeris_variance_m2(source, satellite, t)
      end
    end
  end

  describe "from_cubic_clock_samples/2" do
    # A clock that is a quadratic function of the time, 1e-12 s per second squared.
    defp quadratic(sat, count) do
      for index <- 0..(count - 1)//1 do
        t = 900.0 * index

        %PreciseEphemerisSample{
          sat: sat,
          epoch: %{time_scale: "GPST", jd_whole: 2_459_024.5, jd_fraction: t / 86_400.0},
          position_ecef_m: {2.0e7 + 1_000.0 * t, 1.0e7, 5.0e6},
          clock_s: 1.0e-12 * t * t
        }
      end
    end

    defp clock_at(source, t) do
      start = (2_459_024.5 - 2_451_545.0) * 86_400.0
      {:ok, batch} = Interpolant.states_at_j2000_s(source, ["G01"], [start + t])
      hd(batch.clocks_s)
    end

    test "follows a curved clock that a line cuts" do
      samples = quadratic("G01", 12)
      {:ok, cubic} = PreciseEphemeris.from_cubic_clock_samples(samples)
      {:ok, linear} = PreciseEphemeris.from_samples(samples)
      assert cubic.time_scale == "GPST"

      t = 4_950.0
      assert_in_delta clock_at(cubic, t), 1.0e-12 * t * t, 1.0e-17
      assert_in_delta clock_at(linear, t) - 1.0e-12 * t * t, 1.0e-12 * 450.0 * 450.0, 1.0e-15
    end

    test "takes accuracies and the gap factor, and works as an interpolant" do
      samples = quadratic("G01", 12)
      known = {:known, 4.0}

      accuracy =
        for sample <- samples do
          %PreciseEphemerisAccuracySample{
            sat: sample.sat,
            epoch: sample.epoch,
            position_variance_m2: {known, known, known},
            clock_variance_m2: known
          }
        end

      assert {:ok, source} =
               PreciseEphemeris.from_cubic_clock_samples_with_accuracy(samples, accuracy, gap_threshold_factor: 2.5)

      assert PreciseEphemeris.gap_threshold_factor(source) == 2.5
      {:ok, interpolant} = Interpolant.from_precise_ephemeris_samples(source)
      assert clock_at(interpolant, 4_950.0) == clock_at(source, 4_950.0)

      assert PreciseEphemeris.from_cubic_clock_samples_with_accuracy(samples, tl(accuracy)) ==
               {:error, :accuracy_samples_mismatch}

      assert PreciseEphemeris.from_cubic_clock_samples_with_accuracy(samples, :none) ==
               {:error, :invalid_accuracy_samples}
    end

    test "refuses what from_samples/2 refuses, and every satellite with one sample" do
      samples = quadratic("G01", 12)
      build = &PreciseEphemeris.from_cubic_clock_samples/1
      assert build.([]) == {:error, :empty}
      assert build.(Enum.reverse(samples)) == {:error, {:non_monotonic, "G01"}}
      assert build.(samples ++ quadratic("G02", 1)) == {:error, {:single_sample_satellite, "G02"}}
      assert build.([:sample]) == {:error, :bad_sample}
      assert build.([%{hd(samples) | clock_s: :nan}]) == {:error, :bad_sample}

      assert PreciseEphemeris.from_cubic_clock_samples(samples, factor: 2.0) ==
               {:error, {:invalid_option, :factor}}

      assert {:error, %{field: "gap_threshold_factor"}} =
               PreciseEphemeris.from_cubic_clock_samples(samples, gap_threshold_factor: 1.0)
    end
  end

  describe "PreciseEphemerisStateSample.to_inertial/2" do
    setup do
      {:ok, orientation} = OrbitDetermination.tdb_orientation_handle(646_272_050.0)
      {:ok, orientation: orientation}
    end

    test "turns position and velocity with the Earth", %{product: product, orientation: orientation} do
      [sample | _rest] = SP3.precise_ephemeris_state_samples(product)
      assert {:ok, state} = PreciseEphemerisStateSample.to_inertial(sample, orientation)
      assert_in_delta state.epoch_tdb_seconds, 646_272_050.0, 1.0e-6

      {:ok, {x, y, z}} = EarthOrientationHandle.itrf_to_gcrf_position_m(orientation, sample.position_ecef_m)
      {px, py, pz} = state.position_km
      for {got, want} <- [{px, x}, {py, y}, {pz, z}], do: assert_in_delta(got * 1_000.0, want, 1.0e-6)

      # The speed is that of the earth-fixed velocity plus the rotation at this place.
      {rx, ry, _rz} = sample.position_ecef_m
      {vx, vy, vz} = sample.velocity_ecef_m_s
      rate = 7.292115e-5
      want = :math.sqrt((vx - rate * ry) ** 2 + (vy + rate * rx) ** 2 + vz ** 2)
      {gx, gy, gz} = state.velocity_km_s
      assert_in_delta 1_000.0 * :math.sqrt(gx * gx + gy * gy + gz * gz), want, 0.01
    end

    test "refuses another orientation and a sample that is none", %{product: product, orientation: orientation} do
      [sample | _rest] = SP3.precise_ephemeris_state_samples(product)
      assert PreciseEphemerisStateSample.to_inertial(sample, :now) == {:error, :invalid_orientation}

      assert {:error, _reason} =
               PreciseEphemerisStateSample.to_inertial(%{sample | position_ecef_m: {:nan, 0.0, 0.0}}, orientation)
    end
  end
end

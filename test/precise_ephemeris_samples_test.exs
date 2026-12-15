defmodule Sidereon.GNSS.PreciseEphemerisSamplesTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.{Observables, PreciseEphemeris, PreciseEphemerisSample, SP3}
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.PreciseEphemeris.StateBatch
  alias Sidereon.GNSS.PreciseEphemerisAccuracySample
  alias Sidereon.NIF
  alias Sidereon.Test.CoreGolden

  @sp3_path Path.join(__DIR__, "fixtures/sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3")

  # Two static receivers to exercise the geometry from different look angles.
  @receivers [
    {4_027_894.0, 307_046.0, 4_919_474.0},
    {1_130_000.0, -4_830_000.0, 3_994_000.0}
  ]

  defp gps_sample(prn, j2000_s, position, clock_s, clock_event \\ false) do
    sat = "G" <> String.pad_leading(Integer.to_string(prn), 2, "0")
    sat_sample(sat, j2000_s, position, clock_s, clock_event)
  end

  defp sat_sample(sat, j2000_s, position, clock_s, clock_event) do
    %PreciseEphemerisSample{
      sat: sat,
      epoch: %{time_scale: "GPST", jd_whole: 2_451_545.0, jd_fraction: j2000_s / 86_400.0},
      position_ecef_m: position,
      clock_s: clock_s,
      clock_event: clock_event
    }
  end

  defp float_bits({x, y, z}), do: Enum.map([x, y, z], &float_bits/1)
  defp float_bits(value) when is_float(value), do: <<value::float-64>>

  defp accuracy_sample(sample, variance \\ {:known, 0.0}) do
    %PreciseEphemerisAccuracySample{
      sat: sample.sat,
      epoch: sample.epoch,
      position_variance_m2: {variance, variance, variance},
      clock_variance_m2: variance
    }
  end

  describe "SP3.precise_ephemeris_samples/1" do
    test "extracts one sample per real position record" do
      {:ok, sp3} = SP3.parse(File.read!(@sp3_path))
      samples = SP3.precise_ephemeris_samples(sp3)

      assert is_list(samples)
      refute Enum.empty?(samples)
      assert Enum.all?(samples, &match?(%PreciseEphemerisSample{}, &1))

      sample = hd(samples)
      assert is_binary(sample.sat)
      assert %{time_scale: "GPST", jd_whole: jw, jd_fraction: jf} = sample.epoch
      assert is_float(jw) and is_float(jf)
      assert {x, y, z} = sample.position_ecef_m
      assert is_float(x) and is_float(y) and is_float(z)
      assert is_nil(sample.clock_s) or is_float(sample.clock_s)
      assert is_boolean(sample.clock_event)
    end
  end

  describe "PreciseEphemeris.from_samples/1 validation" do
    test "empty sample set" do
      assert {:error, :empty} = PreciseEphemeris.from_samples([])
    end

    test "single-sample satellite" do
      samples = [gps_sample(21, 0.0, {2.0e7, 1.4e7, 2.1e7}, 1.0e-6)]
      assert {:error, {:single_sample_satellite, "G21"}} = PreciseEphemeris.from_samples(samples)
    end

    test "a set of single-sample satellites names the first in constellation order, then PRN" do
      # Satellite identifiers order by constellation (GPS, GLONASS, Galileo,
      # BeiDou, QZSS, NavIC, SBAS), then by PRN. That is neither the order
      # supplied nor the order of the identifier strings: E05, C01 and R03 name
      # R03, not E05 or C01. Each set lists its satellites out of that order.
      constellation_order = ~w(G30 R02 E03 C04 J05 I06 S07)

      by_constellation =
        for n <- 0..5 do
          sats = Enum.drop(constellation_order, n)
          {Enum.reverse(sats), hd(sats)}
        end

      cases =
        [
          {~w(G22 G21), "G21"},
          {~w(E05 G21), "G21"},
          {~w(E05 C01 R03), "R03"}
        ] ++ by_constellation

      for {sats, expected} <- cases do
        samples =
          sats
          |> Enum.with_index()
          |> Enum.map(fn {sat, i} -> sat_sample(sat, i * 900.0, {2.0e7, 1.4e7, 2.1e7}, nil, false) end)

        accuracy = Enum.map(samples, &accuracy_sample/1)
        error = {:error, {:single_sample_satellite, expected}}

        assert {sats, PreciseEphemeris.from_samples(samples)} == {sats, error}
        assert {sats, PreciseEphemeris.from_samples_with_accuracy(samples, accuracy)} == {sats, error}
        assert {sats, Interpolant.from_samples(samples)} == {sats, error}
        assert {sats, Interpolant.from_samples_with_accuracy(samples, accuracy)} == {sats, error}
      end
    end

    test "a single-sample satellite beside a longer series is accepted and cannot be queried" do
      g22 = gps_sample(22, 0.0, {-2.0e7, 1.4e7, 2.1e7}, 3.0e-6)

      two_node = [
        gps_sample(21, 0.0, {2.0e7, 1.4e7, 2.1e7}, 1.0e-6),
        gps_sample(21, 900.0, {2.01e7, 1.39e7, 2.11e7}, 2.0e-6),
        g22
      ]

      assert {:ok, %PreciseEphemeris{}} = PreciseEphemeris.from_samples(two_node)
      assert {:ok, %Interpolant{}} = Interpolant.from_samples(two_node)

      # Eleven G21 records fill the position stencil, so G21 has interior states.
      g21 =
        for index <- 0..10 do
          step = index * 1.0e4
          clock = 1.0e-6 * (1 + index * index)
          gps_sample(21, index * 900.0, {2.0e7 + step, 1.4e7 - step, 2.1e7 + step}, clock)
        end

      samples = g21 ++ [g22]
      {:ok, g21_only} = PreciseEphemeris.from_samples(g21)

      assert {:ok, %StateBatch{statuses: [:valid]} = expected} =
               Interpolant.states_at_j2000_s(g21_only, ["G21"], [450.0])

      assert {:ok, source} = PreciseEphemeris.from_samples(samples)

      assert {:ok, with_accuracy} =
               PreciseEphemeris.from_samples_with_accuracy(samples, Enum.map(samples, &accuracy_sample/1))

      assert {:ok, interpolant} = Interpolant.from_samples(samples)

      for handle <- [source, with_accuracy, interpolant] do
        assert {:ok, batch} =
                 Interpolant.states_at_j2000_s(handle, ["G21", "G22", "G22"], [450.0, 0.0, 450.0])

        assert batch.statuses == [:valid, :gap, :gap]
        assert tl(batch.results) == [{:error, :epoch_out_of_range}, {:error, :epoch_out_of_range}]
        assert float_bits(hd(batch.positions_ecef_m)) == float_bits(hd(expected.positions_ecef_m))
        assert float_bits(hd(batch.clocks_s)) == float_bits(hd(expected.clocks_s))
      end
    end

    test "non-monotonic epochs" do
      samples = [
        gps_sample(21, 900.0, {1.0e7, 2.0e7, 3.0e7}, nil),
        gps_sample(21, 900.0, {1.0e7, 2.0e7, 3.0e7}, nil)
      ]

      assert {:error, {:non_monotonic, "G21"}} = PreciseEphemeris.from_samples(samples)
    end

    test "mixed time scales" do
      samples = [
        gps_sample(21, 0.0, {1.0e7, 2.0e7, 3.0e7}, nil),
        %{
          gps_sample(21, 900.0, {1.0e7, 2.0e7, 3.0e7}, nil)
          | epoch: %{time_scale: "UTC", jd_whole: 2_451_545.0, jd_fraction: 900.0 / 86_400.0}
        }
      ]

      assert {:error, :mixed_timescale} = PreciseEphemeris.from_samples(samples)
    end

    test "satellite-bearing validation reasons retain the satellite for both constructors" do
      single = [gps_sample(21, 0.0, {1.0e7, 2.0e7, 3.0e7}, nil)]

      repeated_epoch = gps_sample(21, 0.0, {1.0e7, 2.0e7, 3.0e7}, nil)
      non_monotonic = [repeated_epoch, repeated_epoch]

      mixed_time_scales = [
        gps_sample(21, 0.0, {1.0e7, 2.0e7, 3.0e7}, nil),
        %{
          gps_sample(21, 900.0, {1.0e7, 2.0e7, 3.0e7}, nil)
          | epoch: %{time_scale: "UTC", jd_whole: 2_451_545.0, jd_fraction: 900.0 / 86_400.0}
        }
      ]

      # Every integer-nanosecond count has J2000 seconds; a Julian date this
      # large does not (its seconds overflow), so the core refuses it.
      out_of_range_epoch = %{time_scale: "GPST", jd_whole: 1.0e308, jd_fraction: 0.0}

      out_of_range = [
        %{gps_sample(21, 0.0, {1.0e7, 2.0e7, 3.0e7}, nil) | epoch: out_of_range_epoch},
        gps_sample(21, 900.0, {1.0e7, 2.0e7, 3.0e7}, nil)
      ]

      cases = [
        {single, {:single_sample_satellite, "G21"}},
        {non_monotonic, {:non_monotonic, "G21"}},
        {mixed_time_scales, :mixed_timescale},
        {out_of_range, {:out_of_range, "G21"}}
      ]

      for {samples, expected} <- cases do
        assert {:error, ^expected} = PreciseEphemeris.from_samples(samples)

        aligned_accuracy = Enum.map(samples, &accuracy_sample/1)

        assert {:error, ^expected} =
                 PreciseEphemeris.from_samples_with_accuracy(samples, aligned_accuracy)
      end
    end

    test "linear clock sources retain finite offsets outside the microsecond range" do
      clock = 1.0e308

      samples =
        for index <- 0..10 do
          offset = if index == 0, do: clock
          gps_sample(21, index * 900.0, {1.0e7, 2.0e7, 3.0e7}, offset)
        end

      assert {:ok, source} = PreciseEphemeris.from_samples(samples)

      assert {:ok, with_accuracy} =
               PreciseEphemeris.from_samples_with_accuracy(samples, Enum.map(samples, &accuracy_sample/1))

      for handle <- [source, with_accuracy] do
        assert {:ok, %StateBatch{clocks_s: [^clock], statuses: [:valid]}} =
                 PreciseEphemeris.observable_states_at_shared_j2000_s(handle, ["G21"], 0.0)
      end
    end

    test "payload-free validation reasons stay atoms and accuracy failures are satellite-tagged" do
      assert {:error, :empty} = PreciseEphemeris.from_samples([])
      assert {:error, :empty} = PreciseEphemeris.from_samples_with_accuracy([], [])

      samples = [
        gps_sample(21, 0.0, {1.0e7, 2.0e7, 3.0e7}, nil),
        gps_sample(21, 900.0, {1.0e7, 2.0e7, 3.0e7}, nil)
      ]

      assert {:error, :accuracy_samples_mismatch} =
               PreciseEphemeris.from_samples_with_accuracy(samples, [])

      invalid_accuracy = [
        accuracy_sample(hd(samples), {:known, -1.0}),
        accuracy_sample(List.last(samples))
      ]

      assert {:error, {:invalid_accuracy_value, "G21"}} =
               PreciseEphemeris.from_samples_with_accuracy(samples, invalid_accuracy)
    end

    test "native invalid-accuracy validation retains the satellite payload" do
      samples = [
        gps_sample(21, 0.0, {1.0e7, 2.0e7, 3.0e7}, nil),
        gps_sample(21, 900.0, {1.0e7, 2.0e7, 3.0e7}, nil)
      ]

      sample_tuples =
        Enum.map(samples, fn sample ->
          assert {:ok, tuple} = PreciseEphemerisSample.to_nif_tuple(sample)
          tuple
        end)

      {:ok, {letter, prn, epoch_term, _position, clock}} =
        PreciseEphemerisAccuracySample.to_nif_tuple(accuracy_sample(hd(samples)))

      invalid_sidecar =
        {letter, prn, epoch_term, {{:known, -1.0}, {:known, 0.0}, {:known, 0.0}}, clock}

      {:ok, valid_sidecar} =
        PreciseEphemerisAccuracySample.to_nif_tuple(accuracy_sample(List.last(samples)))

      assert {:error, {:invalid_accuracy_value, "G21"}} =
               NIF.precise_samples_from_samples_with_accuracy(
                 sample_tuples,
                 [invalid_sidecar, valid_sidecar],
                 nil
               )
    end

    test "malformed satellite token is returned without raising" do
      samples = [
        %{gps_sample(21, 0.0, {1.0e7, 2.0e7, 3.0e7}, nil) | sat: "not-a-sat"},
        gps_sample(21, 900.0, {1.0e7, 2.0e7, 3.0e7}, nil)
      ]

      assert {:error, {:bad_sat_id, _}} = PreciseEphemeris.from_samples(samples)
    end
  end

  describe "Observables.predict_ranges/3 parity" do
    setup do
      {:ok, sp3} = SP3.parse(File.read!(@sp3_path))
      {:ok, source} = PreciseEphemeris.from_samples(SP3.precise_ephemeris_samples(sp3))
      sat = hd(SP3.satellite_ids(sp3))
      epochs = SP3.epochs_j2000_seconds(sp3)

      # Interior query epochs: midpoints of a handful of node intervals well
      # inside coverage (so light-time back-off stays in range).
      queries =
        epochs
        |> Enum.chunk_every(2, 1, :discard)
        |> Enum.slice(4, 8)
        |> Enum.map(fn [a, b] -> 0.5 * (a + b) end)

      {:ok, sp3: sp3, source: source, sat: sat, queries: queries}
    end

    test "complete SP3 samples reproduce parsed product ranges and clocks",
         %{sp3: sp3, source: source, sat: sat, queries: queries} do
      requests = for q <- queries, rx <- @receivers, do: {sat, rx, q}
      expected = CoreGolden.load("defaults.json")["precise"]
      assert Observables.predict_ranges(source, requests) === Observables.predict_ranges(sp3, requests)

      for {name, handle} <- [{"product", sp3}, {"samples", source}] do
        assert {:ok, rows} = Observables.predict_ranges(handle, requests)
        ranges = expected[name]["ranges"]
        assert length(rows) == length(requests)
        assert length(rows) == length(ranges)

        for {row, [range, transmit, position, clock]} <- Enum.zip(rows, ranges) do
          assert row.geometric_range_m === CoreGolden.f(range)
          assert row.transmit_time_j2000_s === CoreGolden.f(transmit)
          assert row.sat_pos_ecef_m === CoreGolden.tuple3(position)
          assert row.sat_clock_s === CoreGolden.f(clock)
        end
      end
    end

    test "batch result equals per-request results", %{source: source, sat: sat, queries: queries} do
      requests = for q <- queries, rx <- @receivers, do: {sat, rx, q}

      assert {:ok, batch} = Observables.predict_ranges(source, requests)

      per_request =
        Enum.map(requests, fn request ->
          assert {:ok, [row]} = Observables.predict_ranges(source, [request])
          row
        end)

      assert batch == per_request
    end

    test "sample-source accessor aliases expose real observable states", %{source: source, sat: sat, queries: queries} do
      epoch_j2000_s = hd(queries)

      assert sat in PreciseEphemeris.satellites(source)
      assert {:ok, batch} = PreciseEphemeris.observable_states_at_j2000_s(source, [sat], [epoch_j2000_s])
      assert {:ok, shared} = PreciseEphemeris.observable_states_at_shared_j2000_s(source, [sat], epoch_j2000_s)

      assert {:ok, %{position_ecef_m: {x_m, y_m, z_m}, clock_s: clock_s}} =
               StateBatch.element(batch, 0)

      assert {:ok, %{position_ecef_m: {^x_m, ^y_m, ^z_m}, clock_s: ^clock_s}} =
               StateBatch.element(shared, 0)

      [position, clock] = CoreGolden.load("defaults.json")["precise"]["samples"]["interior"]
      assert {x_m, y_m, z_m} === CoreGolden.tuple3(position)
      assert clock_s === CoreGolden.f(clock)
    end

    test "unknown satellite aborts the batch with an error", %{source: source, queries: queries} do
      request = {"G99", hd(@receivers), hd(queries)}
      assert {:error, _reason} = Observables.predict_ranges(source, [request])
    end

    test "malformed request is reported without raising", %{source: source} do
      assert {:error, :invalid_receiver} = Observables.predict_ranges(source, [{"G01", :bad, 0.0}])
      assert {:error, :invalid_request} = Observables.predict_ranges(source, [:not_a_request])
    end
  end
end

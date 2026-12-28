defmodule Sidereon.ConjunctionTest do
  use ExUnit.Case

  alias Sidereon.Conjunction
  alias Sidereon.GNSS.Time
  alias Sidereon.Test.CoreGolden

  @iss_l1 "1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993"
  @iss_l2 "2 25544  51.6414 295.8524 0003435 262.6267 204.2868 15.54005638121106"
  @debris_l1 "1 43115U 18004E   18184.93592192  .00002627  00000-0  42316-4 0  9996"
  @debris_l2 "2 43115  51.6381 296.5429 0001844 127.5881 232.5326 15.56879558 25072"

  @iridium_l1 "1 24946U 97051C   09040.78448243 +.00000153 +00000-0 +47668-4 0  9994"
  @iridium_l2 "2 24946 086.3994 121.7028 0002288 085.1644 274.9812 14.34219863597336"
  @cosmos_l1 "1 22675U 93036A   09040.49834364 -.00000001  00000-0  95251-5 0  9996"
  @cosmos_l2 "2 22675 074.0355 019.4646 0016027 098.7014 261.5952 14.31135643817415"

  test "ISS vs debris finds periodic TCA candidates" do
    assert {:ok, candidates} =
             Sidereon.Conjunction.find_tca_candidates(
               @iss_l1,
               @iss_l2,
               @debris_l1,
               @debris_l2,
               split(~N[2018-07-03 19:25:57]),
               split(~N[2018-07-04 19:25:57]),
               coarse_step_seconds: 60.0
             )

    assert length(candidates) > 5

    for candidate <- candidates do
      assert candidate.tca_seconds_since_window_start >= 0.0
      assert candidate.miss_distance_km > 0.0
    end

    if length(candidates) >= 2 do
      [first, second | _] = candidates
      period_min = (second.tca_seconds_since_window_start - first.tca_seconds_since_window_start) / 60.0
      assert period_min > 80.0 and period_min < 100.0
    end
  end

  test "screen_tca_candidates returns no hits for a tight threshold" do
    assert {:ok, []} =
             Sidereon.Conjunction.screen_tca_candidates(
               @iss_l1,
               @iss_l2,
               [{@debris_l1, @debris_l2}],
               split(~N[2018-07-03 19:25:57]),
               split(~N[2018-07-04 19:25:57]),
               10.0,
               coarse_step_seconds: 60.0
             )
  end

  test "find_tca_conjunctions returns Pc metadata for candidates" do
    assert {:ok, [conjunction | _]} =
             Sidereon.Conjunction.find_tca_conjunctions(
               @iss_l1,
               @iss_l2,
               @debris_l1,
               @debris_l2,
               split(~N[2018-07-03 19:25:57]),
               split(~N[2018-07-04 19:25:57]),
               0.02,
               coarse_step_seconds: 60.0
             )

    assert conjunction.pc >= 0.0
    assert_in_delta conjunction.miss_km, conjunction.candidate.miss_distance_km, 1.0e-9
    assert conjunction.relative_speed_km_s > 0.0
  end

  test "screen_tca_conjunctions returns secondary indexes and conjunctions" do
    assert {:ok, [%{secondary_index: 0, conjunction: conjunction} | _]} =
             Sidereon.Conjunction.screen_tca_conjunctions(
               @iss_l1,
               @iss_l2,
               [{@debris_l1, @debris_l2}],
               split(~N[2018-07-03 19:25:57]),
               split(~N[2018-07-04 19:25:57]),
               10_000.0,
               0.02,
               coarse_step_seconds: 60.0
             )

    assert conjunction.pc >= 0.0
    assert conjunction.candidate.miss_distance_km < 10_000.0
  end

  test "default TCA options select Skyfield 1.54 TEME range minima bit-for-bit" do
    expected = CoreGolden.load("positioning_models.json")["default_tca"]["candidates"]
    start_jd = split(~N[2018-07-03 19:25:57])
    end_jd = split(~N[2018-07-04 19:25:57])

    assert {:ok, default_candidates} =
             Sidereon.Conjunction.find_tca_candidates(@iss_l1, @iss_l2, @debris_l1, @debris_l2, start_jd, end_jd)

    assert {:ok, explicit_zero} =
             Sidereon.Conjunction.find_tca_candidates(
               @iss_l1,
               @iss_l2,
               @debris_l1,
               @debris_l2,
               start_jd,
               end_jd,
               coarse_step_seconds: 0.0,
               time_tolerance_seconds: 0.0
             )

    assert {:ok, fixed_step} =
             Sidereon.Conjunction.find_tca_candidates(
               @iss_l1,
               @iss_l2,
               @debris_l1,
               @debris_l2,
               start_jd,
               end_jd,
               coarse_step_seconds: 60.0,
               time_tolerance_seconds: 1.0e-3
             )

    assert default_candidates == explicit_zero
    refute default_candidates == fixed_step
    assert length(default_candidates) == length(expected)

    for {actual, ref} <- Enum.zip(default_candidates, expected) do
      assert_bits(actual.tca_time_jd_whole, ref["tca_time_jd_whole"])
      assert_bits(actual.tca_time_jd_fraction, ref["tca_time_jd_fraction"])
      assert_bits(actual.tca_time_jd, ref["tca_time_jd"])
      assert_bits(actual.tca_seconds_since_window_start, ref["tca_seconds_since_window_start"])
      assert_bits(actual.miss_distance_km, ref["miss_distance_km"])
      assert_bits(Tuple.to_list(actual.relative_position_km), ref["relative_position_km"])
      assert_bits(Tuple.to_list(actual.relative_velocity_km_s), ref["relative_velocity_km_s"])
    end

    assert {:ok, conjunctions} =
             Sidereon.Conjunction.find_tca_conjunctions(
               @iss_l1,
               @iss_l2,
               @debris_l1,
               @debris_l2,
               start_jd,
               end_jd,
               0.02
             )

    assert Enum.map(conjunctions, & &1.candidate) == default_candidates

    assert {:ok, hits} =
             Sidereon.Conjunction.screen_tca_candidates(
               @iss_l1,
               @iss_l2,
               [{@debris_l1, @debris_l2}],
               start_jd,
               end_jd,
               10_000.0
             )

    assert Enum.map(hits, & &1.candidate) == default_candidates
  end

  describe "covariances propagated to the approach" do
    @window {{2_458_303.0, 0.30968021}, {2_458_303.0, 0.43}}

    defp rows(diagonal) do
      for {value, i} <- Enum.with_index(diagonal), do: for(j <- 0..5, do: if(i == j, do: value, else: 0.0))
    end

    defp objects do
      covariance = rows([1.0e-2, 4.0e-2, 1.0e-2, 1.0e-8, 1.0e-8, 1.0e-8])
      {{{@iss_l1, @iss_l2}, covariance}, {{@debris_l1, @debris_l2}, covariance}}
    end

    test "one approach, the search and the screen give the same result" do
      {primary, secondary} = objects()
      {from, to} = @window
      opts = [forces: [:twobody, :j2], integrator: :dp54, tolerance: 1.0e-9]

      assert {:ok, [_ | _] = found} =
               Conjunction.find_tca_conjunctions_propagated(primary, secondary, from, to, 0.02, opts)

      for conjunction <- found do
        assert conjunction.pc >= 0.0

        assert Conjunction.collision_probability_propagated_at(
                 conjunction.candidate,
                 primary,
                 secondary,
                 0.02,
                 opts
               ) == {:ok, conjunction}
      end

      expected = {:ok, Enum.map(found, &%{secondary_index: 0, conjunction: &1})}

      for parallel <- [true, false] do
        assert Conjunction.screen_tca_conjunctions_propagated(
                 primary,
                 [secondary],
                 from,
                 to,
                 1.0e5,
                 0.02,
                 [parallel: parallel] ++ opts
               ) == expected
      end
    end

    test "process noise widens the covariance" do
      {primary, secondary} = objects()
      {from, to} = @window

      sigma = fn noise ->
        assert {:ok, [conjunction | _]} =
                 Conjunction.find_tca_conjunctions_propagated(primary, secondary, from, to, 0.02, process_noise: noise)

        conjunction.sigma_x_km
      end

      assert sigma.({:rtn_acceleration_psd, 1.0e-12, 1.0e-12, 1.0e-12}) > sigma.(:none)
    end

    test "elements and their two lines are the same satellite" do
      {{lines, covariance} = primary, secondary} = objects()
      {:ok, elements} = Sidereon.parse_tle(elem(lines, 0), elem(lines, 1))
      {from, to} = @window

      assert Conjunction.find_tca_conjunctions_propagated({elements, covariance}, secondary, from, to, 0.02) ==
               Conjunction.find_tca_conjunctions_propagated(primary, secondary, from, to, 0.02)
    end

    test "a refusal names the satellite" do
      {{lines, _} = primary, secondary} = objects()
      {from, to} = @window
      short = {lines, [[1.0]]}
      negative = {lines, rows([-1.0, 1.0, 1.0, 1.0, 1.0, 1.0])}

      assert Conjunction.find_tca_conjunctions_propagated(short, secondary, from, to, 0.02) ==
               {:error, {:primary, {:invalid_covariance, :invalid_dimensions}}}

      assert {:error, {:secondary, {:invalid_covariance, _reason}}} =
               Conjunction.find_tca_conjunctions_propagated(primary, negative, from, to, 0.02)

      assert {:error, {{:secondary, 1}, {:invalid_covariance, _reason}}} =
               Conjunction.screen_tca_conjunctions_propagated(primary, [secondary, negative], from, to, 10.0, 0.02)

      assert Conjunction.find_tca_conjunctions_propagated(primary, secondary, from, to, 0.02, process_noise: {:x, 1}) ==
               {:error, {:invalid_option, :process_noise}}

      assert Conjunction.find_tca_conjunctions_propagated(primary, secondary, from, to, 0.02, forces: []) ==
               {:error, {:invalid_option, :forces}}

      assert Conjunction.find_tca_conjunctions_propagated(primary, secondary, from, to, -1.0) ==
               {:error, {:invalid_field, :hard_body_radius_km}}
    end

    test "the probability at an approach is that of the search" do
      {from, to} = @window
      covariance = [[0.01, 0.0, 0.0], [0.0, 0.04, 0.0], [0.0, 0.0, 0.01]]
      opts = [primary_covariance_km2: covariance, secondary_covariance_km2: covariance]

      assert {:ok, [_ | _] = found} =
               Conjunction.find_tca_conjunctions(@iss_l1, @iss_l2, @debris_l1, @debris_l2, from, to, 0.02, opts)

      for conjunction <- found,
          do: assert(Conjunction.collision_probability_at(conjunction.candidate, 0.02, opts) == {:ok, conjunction})

      assert Conjunction.collision_probability_at(%{}, 0.02) == {:error, :invalid_candidate}
    end
  end

  describe "state vectors at one epoch" do
    defp object(id, position, velocity) do
      %{
        id: id,
        position_km: position,
        velocity_km_s: velocity,
        covariance_km2: [[0.01, 0.0, 0.0], [0.0, 0.01, 0.0], [0.0, 0.0, 0.01]],
        hard_body_radius_km: 0.01
      }
    end

    test "every close pair has a probability or the reason why not" do
      objects = [
        object("a", {7000.0, 0.0, 0.0}, {0.0, 7.5, 0.0}),
        object("b", {7000.1, 0.0, 0.0}, {0.0, 0.0, 7.5}),
        # The velocity of "a": the plane of the encounter does not exist.
        Map.delete(object(nil, {7000.0, 0.2, 0.0}, {0.0, 7.5, 0.0}), :id),
        object("far", {-7000.0, 0.0, 0.0}, {0.0, 7.5, 0.0})
      ]

      assert {:ok, pairs} = Conjunction.screen_states(objects)
      assert length(pairs) == 3
      assert [%{i: 0, j: 1, id1: "a", id2: "b", collision: %{pc: pc}, error: nil} | _] = pairs
      assert pc > 0.0
      assert %{collision: nil, error: error, id1: "a", id2: nil} = Enum.find(pairs, &({&1.i, &1.j} == {0, 2}))
      assert is_binary(error)

      # The threshold leaves the pair without a probability in the result.
      assert {:ok, [%{i: 0, j: 2, collision: nil}]} = Conjunction.screen_states(objects, pc_threshold: 1.0)
      assert Conjunction.screen_states(objects, pc_threshold: -1.0) == {:error, {:invalid_option, :pc_threshold}}
    end

    test "positions alone give the distances" do
      positions = [{7000.0, 0.0, 0.0}, {7000.0, 3.0, 4.0}, {7100.0, 0.0, 0.0}]
      assert Conjunction.screen_positions(positions) == {:ok, [{0, 1, 5.0}]}
      assert Conjunction.screen_positions(positions, miss_threshold_km: 4.0) == {:ok, []}
      assert Conjunction.screen_positions([{1.0, 2.0}]) == {:error, {:invalid_position, 0}}

      assert Conjunction.screen_positions(positions, miss_threshold_km: -1.0) ==
               {:error, {:invalid_option, :miss_threshold_km}}
    end

    test "an object that is not complete is named" do
      object = object("a", {7000.0, 0.0, 0.0}, {0.0, 7.5, 0.0})

      for {changed, key} <- [
            {%{object | id: 5}, :id},
            {%{object | position_km: nil}, :position_km},
            {%{object | covariance_km2: [[1.0]]}, :covariance_km2},
            {%{object | hard_body_radius_km: -1.0}, :hard_body_radius_km},
            {Map.delete(object, :velocity_km_s), :velocity_km_s}
          ],
          do: assert(Conjunction.screen_states([object, changed]) == {:error, {:invalid_object, 1, key}})
    end
  end

  test "standard TCA options accept zero and reject negative values" do
    start_jd = split(~N[2018-07-03 19:25:57])
    end_jd = split(~N[2018-07-04 19:25:57])

    assert {:error, {:invalid_option, :coarse_step_seconds}} =
             Sidereon.Conjunction.find_tca_candidates(
               @iss_l1,
               @iss_l2,
               @debris_l1,
               @debris_l2,
               start_jd,
               end_jd,
               coarse_step_seconds: -1.0
             )

    assert {:error, {:invalid_option, :time_tolerance_seconds}} =
             Sidereon.Conjunction.find_tca_candidates(
               @iss_l1,
               @iss_l2,
               @debris_l1,
               @debris_l2,
               start_jd,
               end_jd,
               time_tolerance_seconds: -1.0e-3
             )
  end

  test "invalid TLE input returns an error" do
    bad_l1 = String.replace(@iss_l1, "25544U", "123456")

    assert {:error, _reason} =
             Sidereon.Conjunction.find_tca_candidates(
               bad_l1,
               @iss_l2,
               @debris_l1,
               @debris_l2,
               split(~N[2018-07-03 19:25:57]),
               split(~N[2018-07-04 19:25:57])
             )
  end

  test "Iridium 33 and Cosmos 2251 TCA lands near the 2009 event" do
    start_epoch = ~N[2009-02-09 18:49:39]

    assert {:ok, candidates} =
             Sidereon.Conjunction.find_tca_candidates(
               @iridium_l1,
               @iridium_l2,
               @cosmos_l1,
               @cosmos_l2,
               split(start_epoch),
               split(~N[2009-02-11 18:49:39]),
               coarse_step_seconds: 60.0
             )

    refute Enum.empty?(candidates)

    closest = Enum.min_by(candidates, & &1.miss_distance_km)
    tca_hours = closest.tca_seconds_since_window_start / 3600.0

    assert_in_delta tca_hours, 22.1, 1.0
    assert closest.miss_distance_km < 10.0
  end

  defp split(epoch) do
    {:ok, split} = Time.epoch_to_split_jd(epoch)
    split
  end

  defp assert_bits(actual, expected_hex) do
    assert :erlang.term_to_binary(actual) == :erlang.term_to_binary(CoreGolden.f(expected_hex))
  end
end

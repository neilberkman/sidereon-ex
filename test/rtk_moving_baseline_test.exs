defmodule Sidereon.GNSS.RTK.MovingBaselineTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Antex
  alias Sidereon.GNSS.RTK.MovingBaseline

  # The exact synthetic five-satellite geometry the sidereon-core moving-baseline
  # golden uses: well-spread satellites with fixed integer ambiguities.
  @c_m_s 299_792_458.0
  @f_l1_hz 1_575_420_000.0

  # {id, {x, y, z}, integer cycles}
  @sats [
    {"G01", {15_000_000.0, 7_000_000.0, 21_000_000.0}, 0},
    {"G02", {-12_000_000.0, 18_000_000.0, 19_000_000.0}, 4},
    {"G03", {20_000_000.0, -10_000_000.0, 17_000_000.0}, -7},
    {"G04", {-19_000_000.0, -13_000_000.0, 20_000_000.0}, 9},
    {"G05", {9_000_000.0, 22_000_000.0, 16_000_000.0}, -3}
  ]

  defp lambda, do: @c_m_s / @f_l1_hz

  defp range_m({sx, sy, sz}, {rx, ry, rz}) do
    dx = sx - rx
    dy = sy - ry
    dz = sz - rz
    :math.sqrt(dx * dx + dy * dy + dz * dz)
  end

  defp add3({ax, ay, az}, {bx, by, bz}), do: {ax + bx, ay + by, az + bz}

  defp sat_meas({id, pos, cycles}, base, rover) do
    %{
      sat: id,
      sd_ambiguity_id: id,
      base_code_m: range_m(pos, base),
      base_phase_m: range_m(pos, base),
      rover_code_m: range_m(pos, rover),
      rover_phase_m: range_m(pos, rover) + cycles * lambda(),
      base_tx_pos: pos,
      rover_tx_pos: pos,
      pos: pos
    }
  end

  defp synth_epoch(base, baseline) do
    rover = add3(base, baseline)
    [reference | nonref] = @sats
    ids = Enum.map(nonref, fn {id, _pos, _c} -> id end)

    %{
      base_position_m: base,
      references: [sat_meas(reference, base, rover)],
      nonref: Enum.map(nonref, &sat_meas(&1, base, rover)),
      ambiguity_ids: ids,
      ambiguity_satellites: Map.new(ids, &{&1, &1}),
      wavelengths_m: Map.new(ids, &{&1, lambda()}),
      offsets_m: Map.new(ids, &{&1, 0.0}),
      float_only_systems: []
    }
  end

  defp opts do
    %{
      model: %{
        code_sigma_m: 0.3,
        phase_sigma_m: 0.003,
        stochastic_model: :simple,
        elevation_weighting: false,
        sagnac: false
      },
      float: %{position_tol_m: 1.0e-3, ambiguity_tol_m: 1.0e-6, max_iterations: 10},
      fixed: %{
        position_tol_m: 1.0e-3,
        ambiguity_tol_m: 1.0e-6,
        max_iterations: 10,
        ratio_threshold: 3.0,
        partial_ambiguity_resolution: false,
        partial_min_ambiguities: 4
      },
      initial_baseline_m: {-30.0, 25.0, -10.0},
      warm_start: true
    }
  end

  @bases [
    {4_075_580.0, 931_854.0, 4_801_568.0},
    {4_075_585.0, 931_860.0, 4_801_572.0},
    {4_075_590.0, 931_867.0, 4_801_575.0}
  ]
  @truth {1.2, -0.85, 0.91}

  test "a required setting that is missing or nil is an error with its name" do
    epochs = [synth_epoch(hd(@bases), @truth)]
    tolerances = [:position_tol_m, :ambiguity_tol_m, :max_iterations]

    for {group, keys} <- [
          model: [:code_sigma_m, :phase_sigma_m],
          float: tolerances,
          fixed: [:ratio_threshold | tolerances]
        ] do
      missing = fn change -> MovingBaseline.solve_epochs(epochs, change.(opts())) end
      assert missing.(&Map.delete(&1, group)) == {:error, {:missing_field, group}}
      assert missing.(&Map.put(&1, group, nil)) == {:error, {:missing_field, group}}

      for key <- keys do
        assert missing.(&elem(pop_in(&1, [group, key]), 1)) == {:error, {:missing_field, key}}
        assert missing.(&put_in(&1, [group, key], nil)) == {:error, {:missing_field, key}}
      end
    end
  end

  test "solve_epochs recovers the fixed baseline per epoch as the base moves" do
    epochs = Enum.map(@bases, &synth_epoch(&1, @truth))
    assert {:ok, solutions} = MovingBaseline.solve_epochs(epochs, opts())
    assert length(solutions) == 3

    {tx, ty, tz} = @truth

    for {solution, base} <- Enum.zip(solutions, @bases) do
      assert solution.status == :fixed
      assert solution.base_position_m == base
      {bx, by, bz} = solution.baseline_m
      assert_in_delta bx, tx, 1.0e-6
      assert_in_delta by, ty, 1.0e-6
      assert_in_delta bz, tz, 1.0e-6

      truth_len = :math.sqrt(tx * tx + ty * ty + tz * tz)
      assert_in_delta solution.baseline_length_m, truth_len, 1.0e-6
    end
  end

  test "the solutions have the covariance of the baseline" do
    assert {:ok, [solution]} = MovingBaseline.solve_epochs([synth_epoch(hd(@bases), @truth)], opts())

    for part <- [solution.float, solution.fixed] do
      assert [[xx, xy, xz], [yx, yy, yz], [zx, zy, zz]] = part.baseline_covariance_m2
      assert Enum.all?([xy - yx, xz - zx, yz - zy], &(abs(&1) < 1.0e-7))
      assert xx > 0.0 and yy > 0.0 and zz > 0.0
    end
  end

  test "antenna corrections move the baseline by the offset of the rover's antenna" do
    epochs = [synth_epoch(hd(@bases), @truth)]
    plain = antenna({0.0, 0.0, 0.0})
    solve = &MovingBaseline.solve_epochs(epochs, Map.put(opts(), :receiver_antenna_corrections, &1))
    assert {:ok, [uncorrected]} = MovingBaseline.solve_epochs(epochs, opts())
    assert {:ok, [same]} = solve.(%{base: plain, rover: plain})
    assert same.baseline_m == uncorrected.baseline_m
    assert {:ok, [moved]} = solve.(%{base: plain, rover: antenna({0.0, 0.0, 0.1})})
    assert_in_delta distance(moved.float.baseline_m, uncorrected.float.baseline_m), 0.1, 1.0e-3
    # The same offset at both ends of a short baseline cancels.
    assert {:ok, [both]} = solve.(%{base: antenna({0.0, 0.0, 0.1}), rover: antenna({0.0, 0.0, 0.1})})
    assert distance(both.float.baseline_m, uncorrected.float.baseline_m) < 1.0e-6
    refused = {:error, {:invalid_option, :receiver_antenna_corrections}}

    for wrong <- [:none, %{base: plain}, %{base: plain, rover: %{plain | frequency: "G99"}}],
        do: assert(solve.(wrong) == refused)
  end

  defp antenna(offset_m) do
    zeros = for zenith <- [0.0, 45.0, 90.0], do: %{grid: :noazi, azimuth_deg: nil, zenith_deg: zenith, value_m: 0.0}

    %{
      frequency: "G01",
      antenna: %Antex.Antenna{
        id: "MADE_UP",
        kind: :receiver,
        type: "MADE_UP",
        serial: "",
        frequencies: [%Antex.Frequency{frequency: "G01", pco_m: offset_m, pcv_samples: zeros}]
      }
    }
  end

  defp distance({ax, ay, az}, {bx, by, bz}), do: range_m({ax, ay, az}, {bx, by, bz})

  test "unknown names in the options and in the settings inside them are refused" do
    epochs = Enum.map(@bases, &synth_epoch(&1, @truth))
    refused = {:error, {:invalid_option, :unheard_of}}
    assert MovingBaseline.solve_epochs(epochs, Map.put(opts(), :unheard_of, 1)) == refused

    for key <- [:model, :float, :fixed] do
      assert MovingBaseline.solve_epochs(epochs, Map.update!(opts(), key, &Map.put(&1, :unheard_of, 1))) == refused
    end
  end
end

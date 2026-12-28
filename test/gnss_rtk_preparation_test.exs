defmodule Sidereon.GNSS.RTKPreparationTest do
  @moduledoc """
  The single steps before an RTK solve, against the solves that do them, and the arcs and
  solves from RINEX over every kind of ephemeris source.
  """
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.EphemerisSource.Function
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.RTK
  alias Sidereon.GNSS.RTK.ArcCycleSlipSplit
  alias Sidereon.GNSS.RTK.DualFrequencyRinexArc
  alias Sidereon.GNSS.RTK.RinexArc
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP.RinexSppSource

  @fixtures Path.join(__DIR__, "fixtures")
  @base {4_075_580.3111, 931_854.0543, 4_801_568.2808}
  @model %{code_sigma_m: 2.0, phase_sigma_m: 0.01, elevation_weighting?: true}

  setup_all do
    sp3 = SP3.load!(Path.join(@fixtures, "sp3/GBM0MGXRAP_20201770000_01D_05M_ORB_120epoch.sp3"))
    base = Observations.load!(Path.join(@fixtures, "obs/WTZR00DEU_R_20201770000_01D_30S_MO_120epoch.rnx"))
    rover = Observations.load!(Path.join(@fixtures, "obs/WTZZ00DEU_R_20201770000_01D_30S_MO_120epoch.rnx"))
    {:ok, interpolant} = Interpolant.from_sp3(sp3)

    {:ok, function} =
      Function.new(
        fn satellite, t, remainder ->
          t = t + remainder

          case EphemerisSource.try_position_optional_clock_selected_at_j2000_s(sp3, satellite, t, t) do
            {:ok, %{} = state} -> Map.take(state, [:position_m, :clock_s])
            _none -> nil
          end
        end,
        time_scale: :gpst
      )

    {:ok, arc} = RTK.build_rinex_rtk_arc(sp3, base, rover, max_epochs: 40)
    {:ok, dual} = RTK.build_dual_frequency_rinex_rtk_arc(sp3, base, rover, max_epochs: 40)

    {:ok,
     sp3: sp3,
     base: base,
     rover: rover,
     function: function,
     wrapped: [interpolant, RinexSppSource.new(sp3)],
     arc: arc,
     dual: dual}
  end

  defp config(arc, preprocessing) do
    %{
      base_m: @base,
      reference: :auto,
      model: @model,
      baseline_prior_sigma_m: 30.0,
      ambiguity_prior_sigma_m: 100.0,
      wavelengths_m: RinexArc.wavelengths_m(arc),
      offsets_m: RinexArc.offsets_m(arc),
      update_opts: %{},
      preprocessing: preprocessing
    }
  end

  # The epochs with a loss of lock of `satellite` at the rover in the epoch `index`.
  defp with_slip(epochs, satellite, index) do
    List.update_at(epochs, index, fn epoch ->
      Map.update!(epoch, :rover, fn rows ->
        Enum.map(rows, &if(&1.satellite_id == satellite, do: %{&1 | lli: 1}, else: &1))
      end)
    end)
  end

  defp satellites(epoch), do: Enum.map(epoch.base, & &1.satellite_id)

  describe "arcs and solves from RINEX" do
    test "are the same over every source with the states of the product", ctx do
      position = {4_075_580.3111, 931_854.0543, 4_801_568.2808}

      for {run, extra} <- [
            {fn source ->
               {:ok, arc} = RTK.build_rinex_rtk_arc(source, ctx.base, ctx.rover, max_epochs: 8)
               RinexArc.epochs(arc) |> Enum.map(&Map.delete(&1, :prediction_epoch))
             end, [ctx.function]},
            {fn source ->
               {:ok, arc} = RTK.build_dual_frequency_rinex_rtk_arc(source, ctx.base, ctx.rover, max_epochs: 8)
               DualFrequencyRinexArc.baseline_epochs(arc) |> Enum.map(&Map.drop(&1, [:prediction_epoch, :gap_epoch]))
             end, [ctx.function]},
            {&RTK.solve_static_rinex_rtk_baseline(&1, ctx.base, ctx.rover, position, max_epochs: 24, model: @model),
             [ctx.function]},
            {&RTK.solve_wide_lane_fixed_rinex_rtk_baseline(&1, ctx.base, ctx.rover, position,
               max_epochs: 24,
               model: @model
             ), [ctx.function]}
          ] do
        expected = run.(ctx.sp3)
        refute match?({:error, _reason}, expected)
        for source <- ctx.wrapped ++ extra, do: assert(run.(source) == expected)
      end
    end

    test "refuse what is no source, and pass on a function that raises", ctx do
      {:ok, failing} = Function.new(fn _satellite, _t, _remainder -> raise "no orbit" end)

      for run <- [
            &RTK.build_rinex_rtk_arc(&1, ctx.base, ctx.rover, []),
            &RTK.build_dual_frequency_rinex_rtk_arc(&1, ctx.base, ctx.rover, []),
            &RTK.solve_static_rinex_rtk_baseline(&1, ctx.base, ctx.rover, @base, []),
            &RTK.solve_wide_lane_fixed_rinex_rtk_baseline(&1, ctx.base, ctx.rover, @base, [])
          ] do
        assert run.(:sp3) == {:error, :invalid_source}
        assert_raise RuntimeError, "no orbit", fn -> run.(failing) end
      end
    end
  end

  test "the solutions have the covariance of the baseline", ctx do
    assert {:ok, solution} =
             RTK.solve_static_rinex_rtk_baseline(ctx.sp3, ctx.base, ctx.rover, @base, max_epochs: 40, model: @model)

    [float, fixed] =
      for part <- [solution.float_solution, solution.fixed_solution] do
        assert [[xx, xy, xz], [yx, yy, yz], [zx, zy, zz]] = part.baseline_covariance_m2
        assert Enum.all?([xy - yx, xz - zx, yz - zy], &(abs(&1) < 1.0e-9 * (xx + yy + zz)))
        assert xx > 0.0 and xx * yy - xy * xy > 0.0
        determinant = xx * (yy * zz - yz * zy) - xy * (yx * zz - yz * zx) + xz * (yx * zy - yy * zx)
        assert determinant > 0.0
        xx + yy + zz
      end

    # Held integers leave less to estimate.
    assert fixed < float
  end

  describe "prepare_cycle_slips/2" do
    test "splits, drops or reports a slip", ctx do
      epochs = ctx.arc |> RinexArc.epochs() |> Enum.take(6) |> Enum.map(&clear_lli/1)
      satellite = hd(satellites(hd(epochs)))
      slipped = with_slip(epochs, satellite, 3)

      assert {:ok, %{epochs: same, dropped_sats: [], split_arcs: _}} = RTK.prepare_cycle_slips(epochs, :error)
      assert Enum.map(same, &satellites/1) == Enum.map(epochs, &satellites/1)

      assert RTK.prepare_cycle_slips(slipped, :error) ==
               {:error, {:cycle_slip_detected, :rover, satellite, 3, [:lli]}}

      assert {:ok, %{epochs: left, dropped_sats: [^satellite]}} = RTK.prepare_cycle_slips(slipped, :drop_satellite)
      assert Enum.all?(left, &(satellite not in satellites(&1)))

      assert {:ok, %{epochs: split, dropped_sats: [], split_arcs: arcs}} = RTK.prepare_cycle_slips(slipped, :split_arc)
      assert Enum.map(split, &satellites/1) == Enum.map(epochs, &satellites/1)
      ids = for epoch <- split, row <- epoch.rover, row.satellite_id == satellite, do: row.ambiguity_id
      assert [first, first, first, second, second, second] = ids
      refute first == second
      assert Enum.any?(arcs, &match?(%ArcCycleSlipSplit{receiver: :rover, satellite_id: ^satellite}, &1))
      # What the step does not read stays as it was.
      assert Enum.map(split, & &1.prediction_epoch) == Enum.map(epochs, & &1.prediction_epoch)
    end

    test "with the other steps gives the arc that a solve prepares", ctx do
      assert {:ok, slips} = RTK.prepare_cycle_slips(ctx.arc, :drop_satellite)
      assert slips.dropped_sats != []
      assert {:ok, smoothed} = RTK.smooth_code(slips.epochs, 10)
      assert {:ok, masked} = RTK.apply_elevation_mask(smoothed, @base, 15.0)
      assert masked.masked_sats != []

      steps = %{cycle_slip: :drop_satellite, hatch_window_cap: 10, elevation_mask_deg: 15.0}
      assert {:ok, whole} = RTK.solve_arc(ctx.arc, config(ctx.arc, steps))
      assert {:ok, prepared} = RTK.solve_arc(masked.epochs, config(ctx.arc, %{cycle_slip: false}))
      assert whole.dropped_sats == slips.dropped_sats
      assert whole.elevation_masked_sats == masked.masked_sats
      assert Enum.map(whole.epochs, & &1.reported_baseline_m) == Enum.map(prepared.epochs, & &1.reported_baseline_m)
      assert whole.references == prepared.references
      assert RTK.reference_satellites(masked.epochs, @base) == {:ok, whole.references}
    end
  end

  test "smooth_code/2 leaves the phase and the first epoch alone", ctx do
    epochs = RinexArc.epochs(ctx.arc)
    assert {:ok, smoothed} = RTK.smooth_code(epochs, 10)
    phases = fn epochs -> for epoch <- epochs, row <- epoch.base ++ epoch.rover, do: row.phase_m end
    codes = fn epochs -> for epoch <- epochs, row <- epoch.base ++ epoch.rover, do: row.code_m end
    assert phases.(smoothed) == phases.(epochs)
    assert codes.([hd(smoothed)]) == codes.([hd(epochs)])
    refute codes.(smoothed) == codes.(epochs)
    # A window of one epoch smooths nothing.
    assert {:ok, single} = RTK.smooth_code(epochs, 1)
    assert Enum.zip_with(codes.(single), codes.(epochs), &abs(&1 - &2)) |> Enum.max() < 1.0e-6
    for cap <- [0, -1, 2.0, nil], do: assert(RTK.smooth_code(epochs, cap) == {:error, {:invalid_option, :window_cap}})
  end

  test "apply_elevation_mask/3 keeps the satellites above the mask", ctx do
    epochs = ctx.arc |> RinexArc.epochs() |> Enum.take(3)
    assert {:ok, %{epochs: all, masked_sats: []}} = RTK.apply_elevation_mask(epochs, @base, -90.0)
    assert Enum.map(all, &satellites/1) == Enum.map(epochs, &satellites/1)
    assert {:ok, %{epochs: some, masked_sats: masked}} = RTK.apply_elevation_mask(epochs, @base, 30.0)
    assert masked != []
    left = Enum.flat_map(some, &satellites/1)
    assert Enum.sort(Enum.uniq(left ++ masked)) == epochs |> Enum.flat_map(&satellites/1) |> Enum.uniq() |> Enum.sort()
    assert RTK.apply_elevation_mask(epochs, @base, :high) == {:error, {:invalid_option, :mask_deg}}
    assert RTK.apply_elevation_mask(epochs, :base, 10.0) == {:error, :invalid_base_position}
  end

  test "reference_satellites/3 takes the stated satellites or refuses them", ctx do
    epochs = ctx.arc |> RinexArc.epochs() |> Enum.take(3)
    assert {:ok, %{"G" => chosen}} = RTK.reference_satellites(epochs, @base)
    assert RTK.reference_satellites(ctx.arc, @base, reference: :auto) == RTK.reference_satellites(ctx.arc, @base)
    other = epochs |> hd() |> satellites() |> Enum.find(&(&1 != chosen))
    assert RTK.reference_satellites(epochs, @base, reference: {:satellite, other}) == {:ok, %{"G" => other}}
    assert RTK.reference_satellites(epochs, @base, reference: {:per_system, %{"G" => other}}) == {:ok, %{"G" => other}}

    assert RTK.reference_satellites(epochs, @base, reference: {:satellite, "G99"}) ==
             {:error, {:reference_satellite_missing, "G99"}}

    for wrong <- [other, {:per_system, %{}}, {:satellite, nil}] do
      assert RTK.reference_satellites(epochs, @base, reference: wrong) == {:error, {:invalid_option, :reference}}
    end

    assert RTK.reference_satellites(epochs, @base, unheard_of: 1) == {:error, {:invalid_option, :unheard_of}}
  end

  describe "prepare_dual_cycle_slips/2" do
    test "gives the epochs that the wide-lane estimate prepares", ctx do
      settings = %{base_m: @base, reference: :auto, min_epochs: 2, tolerance_cycles: 0.5, skip_short_fragments: true}
      epochs = DualFrequencyRinexArc.baseline_epochs(ctx.dual)

      for policy <- [:split_arc, :drop_satellite] do
        assert {:ok, prepared} = RTK.prepare_dual_cycle_slips(ctx.dual, policy: policy)
        assert RTK.prepare_dual_cycle_slips(epochs, policy: policy) |> comparable() == comparable({:ok, prepared})
        assert {:ok, whole} = RTK.fix_wide_lane_rtk_arc(epochs, Map.put(settings, :cycle_slip, %{policy: policy}))
        assert prepared.dropped_sats == whole.dropped_sats
        assert prepared.split_arcs == whole.split_arcs
        assert {:ok, again} = RTK.fix_wide_lane_rtk_arc(prepared.epochs, Map.put(settings, :cycle_slip, false))
        assert again.wide_lane_cycles == whole.wide_lane_cycles
        assert again.references == whole.references
      end
    end

    test "reads its thresholds and refuses what is none", ctx do
      epochs = ctx.dual |> DualFrequencyRinexArc.baseline_epochs() |> Enum.take(3)
      open = [gf_threshold_m: 1.0e6, mw_threshold_cycles: 1.0e6, min_arc_gap_s: 1.0e6]
      cleared = Enum.map(epochs, &clear_dual_lli/1)
      assert {:ok, %{dropped_sats: []}} = RTK.prepare_dual_cycle_slips(cleared, [policy: :error] ++ open)

      assert {:error, {:cycle_slip_detected, receiver, _satellite, 1, reasons}} =
               RTK.prepare_dual_cycle_slips(cleared, policy: :error, min_arc_gap_s: 1.0)

      assert receiver in [:base, :rover]
      assert :data_gap in reasons

      for {key, value} <- [policy: :keep, gf_threshold_m: :wide, mw_threshold_cycles: "4", min_arc_gap_s: {1}] do
        assert RTK.prepare_dual_cycle_slips(epochs, [{key, value}]) == {:error, {:invalid_option, key}}
      end

      assert RTK.prepare_dual_cycle_slips(epochs, unheard_of: 1) == {:error, {:invalid_option, :unheard_of}}
    end
  end

  test "every step refuses no epochs and epochs of another shape" do
    for step <- [
          &RTK.prepare_cycle_slips(&1, :split_arc),
          &RTK.smooth_code(&1, 10),
          &RTK.apply_elevation_mask(&1, @base, 10.0),
          &RTK.reference_satellites(&1, @base),
          &RTK.prepare_dual_cycle_slips/1
        ] do
      assert step.([]) == {:error, :no_epochs}
      assert step.([%{}]) == {:error, {:invalid_epoch_observations, 0}}
      assert step.(:epochs) == {:error, :invalid_epochs}
    end

    assert RTK.prepare_cycle_slips([%{}], :keep) == {:error, {:invalid_option, :policy}}
  end

  # Exact epochs are handles, which differ between two readings of one arc.
  defp comparable({:ok, prepared}) do
    Map.update!(prepared, :epochs, fn epochs -> Enum.map(epochs, &Map.drop(&1, [:gap_epoch, :prediction_epoch])) end)
  end

  defp clear_lli(epoch) do
    clear = fn rows -> Enum.map(rows, &%{&1 | lli: nil}) end
    epoch |> Map.update!(:base, clear) |> Map.update!(:rover, clear)
  end

  defp clear_dual_lli(epoch) do
    clear = fn rows -> Enum.map(rows, &%{&1 | lli1: nil, lli2: nil}) end
    epoch |> Map.update!(:base_observations, clear) |> Map.update!(:rover_observations, clear)
  end
end

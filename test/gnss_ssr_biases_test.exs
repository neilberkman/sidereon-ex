defmodule Sidereon.GNSS.SsrBiasesTest do
  @moduledoc """
  Satellite code and phase biases of a correction service and of the caller in precise
  point positions.
  """
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Geometry
  alias Sidereon.GNSS.HAS
  alias Sidereon.GNSS.Observables
  alias Sidereon.GNSS.PPPCorrections
  alias Sidereon.GNSS.PrecisePositioning
  alias Sidereon.GNSS.PrecisePositioning.Kinematic
  alias Sidereon.GNSS.PrecisePositioning.RAIM
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP.RinexSppSource
  alias Sidereon.GNSS.SSR

  @fixtures Path.join(__DIR__, "fixtures")
  @rx {3_582_105.291, 532_589.7313, 5_232_754.8054}
  @guess {3_582_100.0, 532_580.0, 5_232_750.0, 0.0}
  # Day 4 of week 2111. The corrections hold for 300 s from a minute before the first epoch.
  @epochs [~N[2020-06-25 12:00:00], ~N[2020-06-25 12:00:30]]
  @week 2111
  @tow_s 4 * 86_400 + 43_140
  @c 299_792_458.0
  @f1 1_575_420_000.0
  @f2 1_227_600_000.0
  @g1 @f1 * @f1 / (@f1 * @f1 - @f2 * @f2)
  @g2 1.0 - @g1
  @signals %{code1: "1C", code2: "2P", phase1: "1C", phase2: "2P"}

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    sp3 = SP3.load!(Path.join(@fixtures, "sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3"))

    satellites =
      nav
      |> Geometry.visible(@rx, hd(@epochs), systems: ["G"], elevation_mask_deg: 10.0)
      |> Enum.map(& &1.satellite_id)
      |> Enum.sort()

    true = length(satellites) >= 6
    source = corrected(nav, satellites, 1)
    {:ok, nav: nav, sp3: sp3, satellites: satellites, source: source, arc: arc(source, satellites)}
  end

  # A correction of zero for every orbit and clock, and biases that differ between satellites.
  defp corrected(nav, satellites, indicator, tow_s \\ @tow_s) do
    store = SSR.new()
    :ok = SSR.ingest_has_mt1(store, message(nav, satellites, indicator, rem(tow_s, 3600)), @week, tow_s)
    SSR.CorrectedEphemeris.new(nav, store)
  end

  defp message(nav, satellites, indicator, toh_s) do
    numbers = for "G" <> number <- satellites, do: String.to_integer(number)

    each_signal =
      for {satellite, index} <- Enum.with_index(satellites), signal <- [0, 9], do: {satellite, index, signal}

    %HAS.Message{
      header: %HAS.Header{
        toh_s: toh_s,
        mask: true,
        orbit: true,
        clock_full_set: true,
        clock_subset: false,
        code_bias: true,
        phase_bias: true,
        reserved: 0,
        mask_id: 3,
        iod_set_id: 7
      },
      mask: %HAS.MaskBlock{
        systems: [%HAS.GnssMask{system: :gps, satellites: numbers, signals: [0, 9], cell_mask: nil, nav_message: 0}],
        reserved: 0
      },
      orbit: %HAS.OrbitBlock{
        validity_interval: 10,
        records:
          for satellite <- satellites do
            %HAS.OrbitCorrection{
              sat: satellite,
              nav_message: 0,
              iode: issue(nav, satellite),
              radial_m: 0.0,
              along_m: 0.0,
              cross_m: 0.0
            }
          end
      },
      clock_full_set: %HAS.ClockBlock{
        validity_interval: 10,
        systems: [%HAS.ClockSystem{system: :gps, multiplier_index: 0}],
        records:
          for(s <- satellites, do: %HAS.ClockCorrection{sat: s, nav_message: 0, correction_m: 0.0, do_not_use: false})
      },
      code_bias: %HAS.CodeBiasBlock{
        validity_interval: 10,
        records:
          for(
            {s, index, signal} <- each_signal,
            do: %HAS.CodeBias{sat: s, signal_id: signal, bias_m: 0.1 * index - 0.04 * signal}
          )
      },
      phase_bias: %HAS.PhaseBiasBlock{
        validity_interval: 10,
        records:
          for {s, index, signal} <- each_signal do
            %HAS.PhaseBias{sat: s, signal_id: signal, bias_cycles: 0.05 * index, discontinuity_indicator: indicator}
          end
      }
    }
  end

  # The issue of the record whose reference time is nearest to the first epoch.
  defp issue(nav, satellite) do
    nav
    |> Broadcast.records_detailed()
    |> Enum.filter(&(&1.satellite_id == satellite))
    |> Enum.min_by(&abs(&1.toe.tow_s - @tow_s))
    |> then(& &1.issue_of_data.issue)
  end

  defp arc(source, satellites) do
    for epoch <- @epochs do
      observations =
        for {satellite, index} <- Enum.with_index(satellites) do
          {:ok, seen} = Observables.predict(source, satellite, @rx, epoch)
          code = seen.geometric_range_m - @c * seen.sat_clock_s

          %{
            satellite_id: satellite,
            code_m: code,
            phase_m: code + 15_000.0 + index,
            f1_hz: @f1,
            f2_hz: @f2,
            signals: @signals
          }
        end

      %{epoch: epoch, observations: observations}
    end
  end

  defp solve(source, arc, opts), do: PrecisePositioning.solve_float_epochs(source, arc, [initial_guess: @guess] ++ opts)

  # The biases of a report as rows of the caller.
  defp stated(report) do
    for row <- report.observations do
      %{
        epoch_index: row.epoch_index,
        satellite_id: row.satellite_id,
        ambiguity_id: row.ambiguity_id,
        code_bias_m: row.applied_code_if_m,
        phase_bias_m: row.applied_phase_if_m
      }
    end
  end

  test "a report holds the bias of every observation", ctx do
    assert {:ok, report} = PrecisePositioning.ssr_bias_report(ctx.source, ctx.arc)
    count = 2 * length(ctx.satellites)
    assert %{status: :all_applied, code_failed_count: 0, phase_failed_count: 0} = report
    assert %{code_applied_count: ^count, phase_applied_count: ^count} = report

    for {row, position} <- Enum.with_index(report.observations) do
      index = rem(position, length(ctx.satellites))
      assert row.satellite_id == Enum.at(ctx.satellites, index)
      assert row.code_status == :applied and row.phase_status == :applied
      assert row.code1_report.query_result.signal == {:physical, %{system: "G", code: "1C"}}
      assert row.code2_report.query_result.signal == {:physical, %{system: "G", code: "2P"}}
      # The biases of the message, combined free of the ionosphere and turned to the side of the model.
      combined = @g1 * 0.1 * index + @g2 * (0.1 * index - 0.36)
      assert_in_delta abs(row.applied_code_if_m), abs(combined), 1.0e-9
      phase = @g1 * 0.05 * index * @c / @f1 + @g2 * 0.05 * index * @c / @f2
      assert_in_delta abs(row.applied_phase_if_m), abs(phase), 1.0e-9
    end
  end

  test "a solve takes the biases that the report shows", ctx do
    {:ok, report} = PrecisePositioning.ssr_bias_report(ctx.source, ctx.arc)
    rows = stated(report)
    assert {:ok, plain} = solve(ctx.source, ctx.arc, [])
    assert {:ok, biased} = solve(ctx.source, ctx.arc, ssr_biases: true)
    assert biased != plain
    assert biased.ssr_bias_exclusions == []
    assert solve(ctx.source, ctx.arc, ssr_biases: {:stated, rows}) == {:ok, biased}
    assert solve(RinexSppSource.new(ctx.source), ctx.arc, ssr_biases: [code: true, phase: true]) == {:ok, biased}

    # A bias on the side of the model is the opposite of one in the observation.
    table = Map.new(rows, &{{&1.epoch_index, &1.satellite_id}, &1})

    moved =
      for {%{observations: observations} = epoch, index} <- Enum.with_index(ctx.arc) do
        %{
          epoch
          | observations:
              for o <- observations do
                bias = table[{index, o.satellite_id}]
                %{o | code_m: o.code_m - bias.code_bias_m, phase_m: o.phase_m + bias.phase_bias_m}
              end
        }
      end

    assert {:ok, corrected} = solve(ctx.source, moved, [])
    for axis <- [:x_m, :y_m, :z_m], do: assert_in_delta(corrected.position[axis], biased.position[axis], 1.0e-3)

    assert {:ok, code_only} = solve(ctx.source, ctx.arc, ssr_biases: [phase: false])
    assert code_only != biased
    assert solve(ctx.source, ctx.arc, ssr_biases: %{code: false, phase: false}) == {:ok, plain}
    assert solve(ctx.source, ctx.arc, ssr_biases: false) == {:ok, plain}
  end

  test "every solve takes the biases", ctx do
    [%{epoch: epoch, observations: observations} | _] = ctx.arc
    wavelength = [ambiguity_wavelength_m: @c / @f1]
    {:ok, float} = solve(ctx.source, ctx.arc, ssr_biases: true)

    initial = %{
      position_m: float.position,
      clocks_m: Enum.map(float.epoch_clocks, & &1.rx_clock_m),
      ambiguities_m: float.ambiguities_m
    }

    for solve <- [
          &PrecisePositioning.solve_float(ctx.source, observations, epoch, [initial_guess: @guess] ++ &1),
          &RAIM.fde_float_epoch(ctx.source, observations, epoch, [initial_guess: @guess] ++ &1),
          &PrecisePositioning.solve_ppp_float(ctx.source, ctx.arc, initial, &1),
          &PrecisePositioning.solve_ppp_fixed(ctx.source, ctx.arc, float, wavelength ++ &1),
          &PrecisePositioning.solve_fixed_epochs(ctx.source, ctx.arc, wavelength ++ [initial_guess: @guess] ++ &1),
          &Kinematic.solve_kinematic_ppp(ctx.source, ctx.arc, kinematic(), &1)
        ] do
      assert {:ok, plain} = solve.([])
      assert {:ok, biased} = solve.(ssr_biases: true)
      assert biased != plain
      assert solve.(ssr_biases: [offset: 1]) == {:error, {:invalid_option, :offset}}
    end
  end

  defp kinematic do
    {x, y, z, clock} = @guess

    Map.merge(Kinematic.config(), %{
      initial_state: %{position_m: {x, y, z}, clock_m: clock, ztd_residual_m: 0.0, ambiguities_m: %{}},
      initial_covariance_m2: for(i <- 0..4, do: for(j <- 0..4, do: if(i == j, do: 1.0e4, else: 0.0)))
    })
  end

  test "an observation without its bias is left out and says why", ctx do
    [first | rest] = ctx.arc
    [missing | others] = first.observations
    unnamed = %{missing | signals: nil}
    arc = [%{first | observations: [unnamed | others]} | rest]
    assert {:ok, report} = PrecisePositioning.ssr_bias_report(ctx.source, arc)
    assert %{status: :partially_applied, code_failed_count: 1, phase_failed_count: 1} = report
    assert hd(report.observations).code_status == :observation_signals_unknown

    assert {:ok, solution} = solve(ctx.source, arc, ssr_biases: true)
    satellite = missing.satellite_id

    assert [%{epoch_index: 0, satellite_id: ^satellite, code_bias_missing: true} = excluded] =
             solution.ssr_bias_exclusions

    assert excluded.application.code_status == :observation_signals_unknown

    [row | rows] = stated(elem(PrecisePositioning.ssr_bias_report(ctx.source, ctx.arc), 1))
    assert {:ok, solution} = solve(ctx.source, ctx.arc, ssr_biases: {:stated, rows})
    assert [%{epoch_index: 0, satellite_id: ^satellite, application: nil}] = solution.ssr_bias_exclusions

    assert {:ok, solution} = solve(ctx.source, ctx.arc, ssr_biases: {:stated, [%{row | phase_bias_m: nil} | rows]})
    assert [%{code_bias_missing: false, phase_bias_missing: true}] = solution.ssr_bias_exclusions
  end

  test "an ambiguity has to start anew where the phase bias leaves its arc", ctx do
    {:ok, before} = PrecisePositioning.ssr_bias_report(ctx.source, ctx.arc)
    [row | _] = before.observations
    token = row.phase1_report.query_result.continuity_token
    continuity = %{{row.ambiguity_id, "1C"} => token}

    assert {:ok, %{status: :all_applied}} =
             PrecisePositioning.ssr_bias_report(ctx.source, ctx.arc, continuity: continuity)

    broken = corrected(ctx.nav, ctx.satellites, 2)
    assert {:ok, report} = PrecisePositioning.ssr_bias_report(broken, ctx.arc, continuity: continuity)
    assert report.phase_discontinuity_resets_needed == 2
    assert hd(report.observations).phase_status == :phase_discontinuity_needs_reset
    assert {:ok, solution} = solve(broken, ctx.arc, ssr_biases: [continuity: continuity])
    assert length(solution.ssr_bias_exclusions) == 2

    assert PrecisePositioning.ssr_bias_report(ctx.source, ctx.arc, continuity: %{"G01" => token}) ==
             {:error, {:invalid_option, :continuity}}

    assert PrecisePositioning.ssr_bias_report(ctx.source, ctx.arc, phase: false, continuity: continuity) ==
             {:error, {:option_requires, :continuity, :phase}}
  end

  test "the biases of a store need the source that applies its orbits and clocks", ctx do
    refused = {:error, {:unsupported_option, :ssr_biases}}

    for source <- [ctx.nav, ctx.sp3] do
      assert solve(source, ctx.arc, ssr_biases: true) == refused
      assert PrecisePositioning.ssr_bias_report(source, ctx.arc) == refused
    end

    rows = for row <- stated(elem(PrecisePositioning.ssr_bias_report(ctx.source, ctx.arc), 1)), do: row
    assert {:ok, solution} = solve(ctx.sp3, ctx.arc, ssr_biases: {:stated, rows})
    assert solution.ssr_bias_exclusions == []
    assert PrecisePositioning.ssr_bias_report(ctx.source, []) == {:error, :no_epochs}
    assert PrecisePositioning.ssr_bias_report(:source, ctx.arc) == {:error, :invalid_source}
  end

  test "stated biases that cannot take effect are refused", ctx do
    row = %{epoch_index: 0, satellite_id: hd(ctx.satellites), code_bias_m: 0.1}

    for rows <- [
          [],
          [%{row | epoch_index: 2}],
          [%{row | epoch_index: -1}],
          [%{row | satellite_id: "G99"}],
          [%{row | code_bias_m: nil}],
          [%{row | code_bias_m: :nan}],
          [row, row],
          [Map.put(row, :ambiguity_id, "other")],
          [Map.put(row, :bias_m, 0.1)]
        ] do
      assert {:error, reason} = solve(ctx.source, ctx.arc, ssr_biases: {:stated, rows})
      assert reason == {:invalid_option, :ssr_biases}
    end

    for value <- [:yes, "code", [1], [code: 1]] do
      assert {:error, {:invalid_option, _}} = solve(ctx.source, ctx.arc, ssr_biases: value)
    end
  end

  describe "the rules of the corrections computed before a solve" do
    test "reach the solve and are refused without such a correction", ctx do
      tide = [solid_earth_tide: true]
      arc = arc(ctx.sp3, ctx.satellites)
      assert {:ok, plain} = solve(ctx.sp3, arc, tide)
      assert solve(ctx.sp3, arc, [validity: :strict, solid_earth_tide_constants: :conventions] ++ tide) == {:ok, plain}
      assert solve(ctx.sp3, arc, [validity: :permissive] ++ tide) == {:ok, plain}
      assert {:ok, other} = solve(ctx.sp3, arc, [solid_earth_tide_constants: :iers_routine] ++ tide)
      assert other.position != plain.position

      assert solve(ctx.sp3, arc, solid_earth_tide_constants: :iers_routine) ==
               {:error, {:option_requires, :solid_earth_tide_constants, :solid_earth_tide}}

      assert {:error, {:option_requires, :validity, corrections}} = solve(ctx.sp3, arc, validity: :permissive)
      assert :solid_earth_tide in corrections
      assert {:error, {_, :validity}} = solve(ctx.sp3, arc, [validity: :lenient] ++ tide)
    end

    test "give the same tables", ctx do
      arc = arc(ctx.sp3, ctx.satellites)
      assert {:ok, conventions} = PPPCorrections.build(ctx.sp3, arc, @rx, solid_earth_tide: true)

      assert {:ok, routine} =
               PPPCorrections.build(ctx.sp3, arc, @rx,
                 solid_earth_tide: true,
                 solid_earth_tide_constants: :iers_routine
               )

      assert conventions.tide != routine.tide
    end
  end
end

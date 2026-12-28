defmodule Sidereon.AnySourceGeometryTest do
  @moduledoc """
  Visibility, dilution of precision, predictions and sampled states over every kind of
  ephemeris source, against the product behind it.
  """
  use ExUnit.Case, async: false

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Ephemeris
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.EphemerisSource.Function
  alias Sidereon.GNSS.EphemerisSource.WithIonosphere
  alias Sidereon.GNSS.Geometry
  alias Sidereon.GNSS.Observables
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP.RinexSppSource
  alias Sidereon.GNSS.SSR
  alias Sidereon.NIF

  @fixtures Path.join(__DIR__, "fixtures")
  @rx {3_582_105.291, 532_589.7313, 5_232_754.8054}
  @epoch ~N[2020-06-25 12:00:00]
  @j2000 ~N[2000-01-01 12:00:00]
  @t NaiveDateTime.diff(@epoch, @j2000) / 1.0
  @window {~N[2020-06-25 11:00:00], ~N[2020-06-25 13:00:00]}
  @l1 1_575_420_000.0
  @klobuchar {:klobuchar, {1.0e-8, 0.0, 0.0, 0.0}, {1.0e5, 0.0, 0.0, 0.0}}

  setup_all do
    sp3 = SP3.load!(Path.join(@fixtures, "sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3"))
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    {:ok, interpolant} = Interpolant.from_sp3(sp3)
    zeros = {0.0, 0.0, 0.0, 0.0}
    {:ok, with_sets} = WithIonosphere.new(sp3, gps: %{alpha: zeros, beta: zeros})

    {
      :ok,
      # A store without corrections and the broadcast state where one is missing.
      sp3: sp3,
      nav: nav,
      gps: for("G" <> _ = satellite <- SP3.satellite_ids(sp3), do: satellite),
      up: Geometry.dop(sp3, @rx, @epoch, systems: ["G"], elevation_mask_deg: 10.0).satellites,
      precise: [interpolant, with_sets, RinexSppSource.new(sp3), RinexSppSource.with_broadcast_context(sp3, nav)],
      navigation: [SSR.CorrectedEphemeris.new(nav, SSR.new(), fallback_to_broadcast: true), RinexSppSource.new(nav)],
      function: function(sp3)
    }
  end

  defp function(product) do
    {:ok, source} =
      Function.new(
        fn satellite, t, remainder ->
          t = t + remainder

          case EphemerisSource.try_position_optional_clock_selected_at_j2000_s(product, satellite, t, t) do
            {:ok, %{} = state} -> Map.take(state, [:position_m, :clock_s])
            _none -> nil
          end
        end,
        time_scale: :gpst
      )

    source
  end

  defp calls(satellites, up) do
    chosen = [satellites: satellites, elevation_mask_deg: 10.0]
    requests = Enum.map(satellites, &{&1, @rx, @epoch})
    window = %{from: elem(@window, 0), to: elem(@window, 1), step_s: 1800}

    [
      &Geometry.visible(&1, @rx, @epoch, chosen),
      &Geometry.dop(&1, @rx, @epoch, chosen),
      &Geometry.dop(&1, @rx, @epoch, [light_time: true, weights: :elevation] ++ chosen),
      &Geometry.dop_series(&1, @rx, @window, 1800, chosen),
      &Geometry.visibility_series(&1, @rx, @window, 600, chosen),
      &Geometry.passes(&1, @rx, @window, 600, chosen),
      &Observables.predict_all(&1, @rx, @epoch, satellites: satellites, carrier_hz: @l1),
      &Observables.predict_batch(&1, requests, carrier_hz: @l1),
      &Observables.predict_batch_with_media(&1, requests, carrier_hz: @l1, troposphere: true, ionosphere: @klobuchar),
      &Observables.predict_ranges(&1, Enum.map(up, fn satellite -> {satellite, @rx, @t} end), troposphere: true),
      &Observables.states(&1, satellites, @t),
      &Observables.transmit_state(&1, hd(up), @rx, @epoch),
      &Observables.pseudorange_transmit_state(&1, hd(up), @rx, @epoch, 2.3e7),
      &Observables.pseudorange_transmit_geometry(&1, hd(up), @rx, @epoch, 2.3e7),
      &Observables.emission_media_batch(&1, Enum.map(satellites, fn satellite -> {satellite, @t} end), @rx,
        troposphere: true
      ),
      &Ephemeris.sample(&1, satellites, window)
    ]
  end

  # The numbers of two results differ by less than the distance a satellite moves in the
  # rounding of its epoch, and everything else is the same.
  defp assert_near(found, expected) when is_float(found) and is_float(expected) do
    assert_in_delta found, expected, 5.0e-3
  end

  defp assert_near(found, expected) when is_struct(found),
    do: assert_near(Map.from_struct(found), Map.from_struct(expected))

  defp assert_near(found, expected) when is_tuple(found), do: assert_near(Tuple.to_list(found), Tuple.to_list(expected))

  defp assert_near(found, expected) when is_map(found) do
    assert Map.keys(found) == Map.keys(expected)
    # The function states no relativistic term.
    for {key, value} <- found, key != :sat_clock_relativity_s, do: assert_near(value, expected[key])
  end

  defp assert_near([_ | _] = found, expected) do
    assert length(found) == length(expected)
    found |> Enum.zip(expected) |> Enum.each(fn {a, b} -> assert_near(a, b) end)
  end

  defp assert_near(found, expected), do: assert(found == expected)

  test "wrapped precise products give what the product gives", ctx do
    for call <- calls(ctx.gps, ctx.up) do
      expected = call.(ctx.sp3)
      refute match?({:error, _}, expected)
      for source <- ctx.precise, do: assert(call.(source) == expected)
    end
  end

  test "a corrected navigation product without corrections gives what the product gives", ctx do
    for call <- calls(ctx.gps, ctx.up) do
      expected = call.(ctx.nav)
      refute match?({:error, _}, expected)
      for source <- ctx.navigation, do: assert(call.(source) == expected)
    end
  end

  test "a function of the caller gives what the product behind it gives", ctx do
    for call <- calls(ctx.gps, ctx.up), do: assert_near(call.(ctx.function), call.(ctx.sp3))
    assert NIF.callback_running() == 0
  end

  test "a function of the caller lists no satellites", ctx do
    missing = {:error, {:missing_field, :satellites}}
    assert Geometry.visible(ctx.function, @rx, @epoch) == missing
    assert Geometry.dop(ctx.function, @rx, @epoch) == missing
    assert Geometry.dop_series(ctx.function, @rx, @window, 600) == missing
    assert Geometry.visibility_series(ctx.function, @rx, @window, 600) == missing
    assert Geometry.passes(ctx.function, @rx, @window, 600) == missing
    assert Observables.predict_all(ctx.function, @rx, @epoch) == missing
  end

  test "a failure of the function of the caller ends the call and leaves nothing behind", ctx do
    {:ok, raising} = Function.new(fn _satellite, _t, _remainder -> raise "no state" end, time_scale: :gpst)

    for call <- calls(Enum.take(ctx.gps, 6), Enum.take(ctx.up, 2)) do
      assert_raise RuntimeError, "no state", fn -> call.(raising) end
    end

    assert NIF.callback_running() == 0
  end

  test "another value is no source", ctx do
    for call <- calls(ctx.gps, ctx.up) do
      result = call.(:sp3)
      refused = {:error, :invalid_source}
      assert result == refused or (is_list(result) and Enum.uniq(result) == [refused])
    end
  end

  test "a precise product answers outside its records only when that is asked for", ctx do
    beyond = ~N[2020-06-26 00:05:00]
    outside = {:error, :outside_coverage}
    assert Geometry.visible(ctx.sp3, @rx, beyond) == outside
    assert Geometry.dop(ctx.sp3, @rx, beyond) == outside
    assert [_ | _] = Geometry.visible(ctx.sp3, @rx, beyond, extrapolate: true)
    assert Observables.transmit_state(ctx.sp3, hd(ctx.gps), @rx, beyond) == outside
    assert {:ok, _} = Observables.transmit_state(ctx.sp3, hd(ctx.gps), @rx, beyond, extrapolate: true)

    window = %{from: ~N[2020-06-25 23:55:00], to: beyond, step_s: 300}
    assert [%{status: :ok}, _, %{status: :no_ephemeris, x_m: nil}] = Ephemeris.sample(ctx.sp3, [hd(ctx.gps)], window)
    assert [_, _, %{status: :ok}] = Ephemeris.sample(ctx.sp3, [hd(ctx.gps)], window, extrapolate: true)
  end

  test "a window with more samples than allowed is refused before the source is read", ctx do
    {:ok, untouched} =
      Function.new(fn _satellite, _t, _remainder -> flunk("the source was read") end, time_scale: :gpst)

    chosen = [satellites: ctx.gps, max_samples: 12]
    many = {:error, :too_many_samples}
    assert Geometry.dop_series(untouched, @rx, @window, 600, chosen) == many
    assert Geometry.visibility_series(untouched, @rx, @window, 600, chosen) == many
    assert Geometry.passes(untouched, @rx, @window, 600, chosen) == many
    assert length(Geometry.visibility_series(ctx.sp3, @rx, @window, 600, max_samples: 13)) == 13

    window = %{from: elem(@window, 0), to: elem(@window, 1), step_s: 600}
    assert Ephemeris.sample(untouched, ["G01", "G02"], window, max_rows: 25) == many
    assert length(Ephemeris.sample(ctx.sp3, ["G01", "G02"], window, max_rows: 26)) == 26

    for value <- [0, -1, 1.0, :all] do
      assert Geometry.passes(ctx.sp3, @rx, @window, 600, max_samples: value) ==
               {:error, {:invalid_option, :max_samples}}

      assert Ephemeris.sample(ctx.sp3, ["G01"], window, max_rows: value) == {:error, {:invalid_option, :max_rows}}
    end
  end

  test "options that say nothing or contradict each other are refused", ctx do
    for {opts, reason} <- [
          {[satellites: []], {:invalid_option, :satellites}},
          {[satellites: ["G01", 2]], {:invalid_option, :satellites}},
          {[satellites: ["G01", "G02", "G01"]], {:invalid_input, "satellites", "G01 is named twice"}},
          {[systems: []], {:invalid_option, :systems}},
          {[elevation_mask_deg: :low], {:invalid_option, :elevation_mask_deg}},
          {[elevation: 5.0], {:invalid_option, :elevation}}
        ] do
      assert Geometry.visible(ctx.sp3, @rx, @epoch, opts) == {:error, reason}
      assert Geometry.dop(ctx.sp3, @rx, @epoch, opts) == {:error, reason}
      assert Geometry.dop_series(ctx.sp3, @rx, @window, 600, opts) == {:error, reason}
      assert Geometry.visibility_series(ctx.sp3, @rx, @window, 600, opts) == {:error, reason}
      assert Geometry.passes(ctx.sp3, @rx, @window, 600, opts) == {:error, reason}
    end

    assert Geometry.dop(ctx.sp3, @rx, @epoch, satellites: ctx.gps, systems: ["G"]) ==
             {:error, {:incompatible_options, [:satellites, :systems]}}

    assert Observables.predict_all(ctx.sp3, @rx, @epoch, satellites: []) == {:error, {:invalid_option, :satellites}}

    assert Observables.predict_ranges(ctx.sp3, [], carrier_hz: @l1) ==
             {:error, {:option_requires, :carrier_hz, :ionosphere}}

    assert Observables.predict_ranges(ctx.sp3, [{"G01", @rx, @t}], ionosphere: @klobuchar) ==
             {:error, {:missing_field, :carrier_hz}}
  end

  test "the stated satellites are those of the systems", ctx do
    assert Geometry.visible(ctx.sp3, @rx, @epoch, systems: ["G"]) ==
             Geometry.visible(ctx.sp3, @rx, @epoch, satellites: ctx.gps)

    dop = Geometry.dop(ctx.sp3, @rx, @epoch, systems: ["G"])

    assert Geometry.dop(ctx.sp3, @rx, @epoch, satellites: ctx.gps).satellites |> Enum.sort() ==
             Enum.sort(dop.satellites)
  end

  test "the state at the transmission is what the prediction is made of", ctx do
    %{satellites: [satellite | _]} = Geometry.dop(ctx.sp3, @rx, @epoch, systems: ["G"])
    assert {:ok, predicted} = Observables.predict(ctx.sp3, satellite, @rx, @epoch)
    assert {:ok, state} = Observables.transmit_state(ctx.sp3, satellite, @rx, @epoch)
    assert state.geometric_range_m == predicted.geometric_range_m
    assert state.clock_s == predicted.sat_clock_s
    assert state.position_ecef_m == predicted.sat_pos_ecef_m
    assert state.los_unit == predicted.los_unit

    assert {:ok, rotated} = Geometry.sagnac_rotate_ecef_m(state.transmit_position_ecef_m, state.signal_flight_time_s)
    for axis <- 0..2, do: assert_in_delta(elem(rotated, axis), elem(state.position_ecef_m, axis), 1.0e-6)

    # The first-order term agrees with the rotation to a fraction of a millimetre.
    assert {:ok, range} = Geometry.sagnac_range_m(state.transmit_position_ecef_m, @rx)
    assert_in_delta range, state.geometric_range_m, 1.0e-3

    assert {:ok, placed} = Observables.pseudorange_transmit_geometry(ctx.sp3, satellite, @rx, @epoch, 2.3e7)
    assert {:ok, measured} = Observables.pseudorange_transmit_state(ctx.sp3, satellite, @rx, @epoch, 2.3e7)
    assert measured.transmit_time_j2000_s == placed.transmit_time_j2000_s
    assert measured.geometric_range_m == placed.geometric_range_m
    assert measured.position_ecef_m == placed.sat_pos_ecef_m
    assert measured.position_ecef_m == measured.transmit_position_ecef_m
    assert measured.los_unit == placed.los_unit
  end

  test "the delays of a direction are those of the prediction in it", ctx do
    %{satellites: [satellite | _]} = Geometry.dop(ctx.sp3, @rx, @epoch, systems: ["G"])
    opts = [carrier_hz: @l1, troposphere: true, ionosphere: @klobuchar]
    assert {:ok, whole} = Observables.predict_with_media(ctx.sp3, satellite, @rx, @epoch, opts)
    assert {:ok, [range]} = Observables.predict_ranges(ctx.sp3, [{satellite, @rx, @t}], opts)
    assert range.media == whole.media
    assert range.range_m == whole.range_m
    assert range.geometric_range_m == whole.prediction.geometric_range_m

    place = Sidereon.Coordinates.to_geodetic({3_582.105291, 532.5897313, 5_232.7548054})
    radians = &(&1 * :math.pi() / 180.0)
    receiver = {radians.(place.latitude), radians.(place.longitude), place.altitude_km * 1000.0}
    direction = {radians.(whole.prediction.azimuth_deg), radians.(whole.prediction.elevation_deg)}
    assert {:ok, media} = Observables.media_corrections(receiver, direction, @epoch, opts)
    for key <- [:troposphere_m, :ionosphere_m, :total_m], do: assert_in_delta(media[key], whole.media[key], 1.0e-6)

    assert Observables.media_corrections(receiver, direction, @epoch) == {:error, {:missing_field, :troposphere}}

    assert Observables.media_corrections(receiver, direction, @epoch, ionosphere: @klobuchar) ==
             {:error, {:missing_field, :carrier_hz}}

    assert Observables.media_corrections(receiver, direction, @epoch, troposphere: true, carrier_hz: @l1) ==
             {:error, {:option_requires, :carrier_hz, :ionosphere}}
  end

  test "states and their gaps keep the order of the satellites", ctx do
    assert {:ok, batch} = Observables.states(ctx.sp3, ["G01", "G99", "G02"], [@t, @t, @t + 60.0])
    assert {:ok, shared} = Observables.states(ctx.sp3, ["G01"], @t)
    assert [first, {:nan, :nan, :nan}, _] = batch.positions_ecef_m
    assert shared.positions_ecef_m == [first]
  end

  describe "matrices of a geometry" do
    setup ctx do
      chosen = [satellites: ctx.gps, elevation_mask_deg: 10.0]
      dop = Geometry.dop(ctx.sp3, @rx, @epoch, chosen)

      # The planning lines of sight point at the state at the reception.
      {:ok, states} = Observables.states(ctx.sp3, dop.satellites, @t)
      {x, y, z} = @rx

      rows =
        for {sx, sy, sz} <- states.positions_ecef_m do
          {dx, dy, dz} = {sx - x, sy - y, sz - z}
          range = :math.sqrt(dx * dx + dy * dy + dz * dz)
          {{dx / range, dy / range, dz / range}, 1.0}
        end

      place = Sidereon.Coordinates.to_geodetic({x / 1000.0, y / 1000.0, z / 1000.0})
      {:ok, dop: dop, rows: rows, lat: place.latitude * :math.pi() / 180.0, lon: place.longitude * :math.pi() / 180.0}
    end

    test "belong to the dilution of precision", %{rows: rows, lat: lat, lon: lon, dop: dop} do
      assert {:ok, q} = Geometry.cofactor(rows, lat, lon)
      trace = q.state |> Enum.with_index() |> Enum.map(fn {row, index} -> Enum.at(row, index) end) |> Enum.sum()
      assert_in_delta :math.sqrt(trace), dop.gdop, 1.0e-9
      [[qe, _, _], [_, qn, _], [_, _, qu]] = q.position_enu
      assert_in_delta :math.sqrt(qe + qn), dop.hdop, 1.0e-9
      assert_in_delta :math.sqrt(qu), dop.vdop, 1.0e-9

      assert {:ok, covariance} = Geometry.position_covariance(rows, lat, lon, 4.0)

      for {a, b} <- Enum.zip(List.flatten(covariance.enu_m2), List.flatten(q.position_enu)),
          do: assert_in_delta(a, 4.0 * b, 1.0e-12)

      assert {:ok, rotated} = Geometry.rotate_covariance_ecef_to_enu(covariance.ecef_m2, lat, lon)
      for {a, b} <- Enum.zip(List.flatten(rotated), List.flatten(covariance.enu_m2)), do: assert_in_delta(a, b, 1.0e-12)

      assert {:ok, ellipse} = Geometry.error_ellipse(rows, lat, lon, 4.0, 0.95)
      assert_in_delta ellipse.chi_square_scale, -2.0 * :math.log(0.05), 1.0e-9
      # The squares of the axes sum to the scaled trace of the horizontal block.
      assert_in_delta ellipse.semi_major_m ** 2 + ellipse.semi_minor_m ** 2,
                      ellipse.chi_square_scale * 4.0 * (qe + qn),
                      1.0e-9

      assert ellipse.semi_major_m >= ellipse.semi_minor_m
    end

    test "are the same from design rows", %{rows: rows, lat: lat, lon: lon} do
      {:ok, rotation} = Geometry.ecef_to_enu_rotation(lat, lon)
      design = for {{x, y, z}, weight} <- rows, do: {[-x, -y, -z, 1.0], weight}
      assert {:ok, expected} = Geometry.dop_with_convention(rows, lat, lon)
      assert {:ok, found} = Geometry.dop_from_design_rows(design, rotation)
      for {key, value} <- expected, do: assert_in_delta(found[key], value, 1.0e-12)
      assert {:ok, q} = Geometry.cofactor(rows, lat, lon)
      assert {:ok, other} = Geometry.cofactor_from_design_rows(design, rotation)

      for {a, b} <- Enum.zip(List.flatten(other.state), List.flatten(q.state)), do: assert_in_delta(a, b, 1.0e-12)

      for {a, b} <- Enum.zip(List.flatten(other.position_rotated), List.flatten(q.position_enu)),
          do: assert_in_delta(a, b, 1.0e-12)
    end

    test "refuse malformed input by its name", %{rows: rows, lat: lat, lon: lon} do
      {:ok, rotation} = Geometry.ecef_to_enu_rotation(lat, lon)
      assert {:error, {:invalid_input, "rows", _}} = Geometry.cofactor([{{1.0, 0.0}, 1.0}], lat, lon)
      assert {:error, {:invalid_input, "rows", _}} = Geometry.position_covariance(:rows, lat, lon, 1.0)
      assert Geometry.cofactor(Enum.take(rows, 3), lat, lon) == {:error, :too_few_satellites}
      assert Geometry.cofactor(rows, :nan, lon) == {:error, :invalid_receiver}
      assert {:error, _} = Geometry.error_ellipse(rows, lat, lon, 1.0, 1.0)
      assert {:error, {:invalid_input, "confidence", _}} = Geometry.error_ellipse(rows, lat, lon, 1.0, nil)
      assert Geometry.dop_from_design_rows([], rotation) == {:error, :too_few_satellites}
      assert {:error, {:invalid_input, "rotation", _}} = Geometry.dop_from_design_rows([{[1.0, 1.0], 1.0}], [[1.0]])
      assert {:error, {:invalid_input, "covariance_ecef_m2", _}} = Geometry.rotate_covariance_ecef_to_enu([], lat, lon)
      assert Geometry.sagnac_range_m({1.0, 2.0}, @rx) == {:error, :invalid_satellite}

      assert Geometry.sagnac_range_m({2.0e7, 0.0, 0.0}, @rx, speed_of_light_m_s: 0.0) ==
               {:error, {:invalid_option, :speed_of_light_m_s}}
    end
  end

  test "the group delay and the variance are those that a solve reads", ctx do
    assert {:ok, placed} = Observables.pseudorange_transmit_geometry(ctx.nav, "G05", @rx, @epoch, 2.3e7)
    assert {:ok, delay} = EphemerisSource.single_frequency_group_delay_s(ctx.nav, "G05", @epoch)
    assert is_float(delay) and delay == placed.single_frequency_group_delay_s
    assert EphemerisSource.single_frequency_group_delay_s(ctx.nav, "G05", @t) == {:ok, delay}

    for source <- ctx.navigation,
        do: assert(EphemerisSource.single_frequency_group_delay_s(source, "G05", @epoch) == {:ok, delay})

    assert EphemerisSource.single_frequency_group_delay_s(ctx.sp3, "G05", @epoch) == {:ok, nil}

    assert {:ok, variance} = EphemerisSource.ephemeris_variance_m2(ctx.nav, "G05", @epoch)
    assert variance > 0.0
    assert EphemerisSource.ephemeris_variance_m2(ctx.nav, "G05", @epoch, selection_epoch: @t) == {:ok, variance}
    assert EphemerisSource.ephemeris_variance_m2(ctx.function, "G05", @epoch) == {:ok, 0.0}

    {:ok, stated} =
      Function.new(
        fn _satellite, _t, _remainder ->
          %{position_m: {2.6e7, 0.0, 0.0}, clock_s: 0.0, group_delay_s: 2.5e-9, variance_m2: 9.0}
        end,
        time_scale: :gpst
      )

    assert EphemerisSource.single_frequency_group_delay_s(stated, "G05", @epoch) == {:ok, 2.5e-9}
    assert EphemerisSource.ephemeris_variance_m2(stated, "G05", @epoch) == {:ok, 9.0}

    assert EphemerisSource.ephemeris_variance_m2(:nav, "G05", @epoch) == {:error, :invalid_source}
    assert EphemerisSource.ephemeris_variance_m2(ctx.nav, "G05", :now) == {:error, {:invalid_field, :epoch}}
    assert EphemerisSource.ephemeris_variance_m2(ctx.nav, "G05", @epoch, at: 1) == {:error, {:invalid_option, :at}}
    assert {:error, _} = EphemerisSource.single_frequency_group_delay_s(ctx.nav, "X05", @epoch)
  end
end

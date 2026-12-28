defmodule Sidereon.TideGravityTest do
  use ExUnit.Case, async: true

  alias Sidereon.Forces
  alias Sidereon.Forces.PropagationError
  alias Sidereon.Forces.SolidEarthPoleTideGravity
  alias Sidereon.Forces.SolidEarthTideGravity
  alias Sidereon.Forces.SphericalHarmonicGravity
  alias Sidereon.Forces.SphericalHarmonicGravity.SphericalHarmonicCoefficient
  alias Sidereon.Propagator
  alias Sidereon.Propagator.PropagationContext

  @state {646_272_000.0, {7000.0, 300.0, 200.0}, {0.1, 6.0, 4.4}}

  setup_all do
    %{context: PropagationContext.with_body_fixed_frame_provider(PropagationContext.new(), :tdb)}
  end

  test "the tides with their default constants are the built-in forces", %{context: context} do
    for {built_in, tide} <- [
          {:solid_earth_tide, SolidEarthTideGravity.default()},
          {:solid_earth_pole_tide, SolidEarthPoleTideGravity.default()}
        ] do
      acceleration = Forces.acceleration(built_in, @state, context: context)
      assert {:ok, {_, _, _}} = acceleration
      assert Forces.acceleration(tide, @state, context: context) === acceleration
    end

    tide = SolidEarthTideGravity.default()
    other = %{tide | gm_moon_km3_s2: 2 * tide.gm_moon_km3_s2}

    refute Forces.acceleration(other, @state, context: context) ===
             Forces.acceleration(tide, @state, context: context)

    # A tide is a force of a propagation too.
    propagate = &Propagator.propagate_state(@state, [646_272_600.0], [context: context] ++ &1)
    assert {:ok, [_state]} = propagate.(additional_forces: [tide])
    assert propagate.(additional_forces: [tide]) === propagate.(additional_forces: [:solid_earth_tide])
    refute propagate.(additional_forces: [other]) === propagate.(additional_forces: [tide])

    assert {:error, %PropagationError{}} = Forces.acceleration(tide, @state)

    assert {:error, %PropagationError{detail: %{reason: {:invalid_input, :gm_sun_km3_s2}}}} =
             Forces.acceleration(%{tide | gm_sun_km3_s2: nil}, @state, context: context)

    assert {:error, %PropagationError{detail: %{reason: {:invalid_input, :tide_system}}}} =
             Forces.acceleration(%{tide | tide_system: :other}, @state, context: context)
  end

  test "a tide takes the constants of a gravity model" do
    {:ok, gravity} = SphericalHarmonicGravity.egm96_truncated(4, 4)
    tide = SolidEarthTideGravity.for_geopotential(gravity)
    assert tide.mu_earth_km3_s2 === SphericalHarmonicGravity.mu_km3_s2(gravity)
    assert tide.reference_radius_km === SphericalHarmonicGravity.reference_radius_km(gravity)
    assert tide.tide_system === SphericalHarmonicGravity.tide_system(gravity)
    assert tide.gm_sun_km3_s2 === SolidEarthTideGravity.default().gm_sun_km3_s2
  end

  test "the coefficient corrections follow the bodies", %{context: context} do
    tide = %{SolidEarthTideGravity.default() | frequency_dependent: false}
    sun = {1.2e8, 0.8e8, 0.3e8}
    moon = {-2.0e5, 3.0e5, 1.0e5}
    corrections = &SolidEarthTideGravity.coefficient_corrections_for_bodies(&1, sun, moon)

    assert {:ok, [%SphericalHarmonicCoefficient{} | _] = one} = corrections.(tide)
    assert one |> Enum.map(& &1.degree) |> Enum.uniq() |> Enum.sort() == [2, 3, 4]

    heavier = &%{tide | gm_sun_km3_s2: &1 * tide.gm_sun_km3_s2, gm_moon_km3_s2: &1 * tide.gm_moon_km3_s2}
    # A zero or tide-free field leaves out a permanent part, which no body changes.
    {:ok, two} = corrections.(heavier.(2))
    {:ok, three} = corrections.(heavier.(3))

    for {%{c: c1, s: s1}, %{c: c2, s: s2}, %{c: c3, s: s3}} <- Enum.zip([one, two, three]) do
      assert_in_delta c3 - c2, c2 - c1, 1.0e-20
      assert_in_delta s3 - s2, s2 - s1, 1.0e-20
    end

    assert {:ok, [_ | _]} = SolidEarthTideGravity.coefficient_corrections_at_epoch(tide, 646_272_000, context)

    assert {:error, %PropagationError{}} =
             SolidEarthTideGravity.coefficient_corrections_at_epoch(tide, 646_272_000, PropagationContext.new())

    assert {:error, %PropagationError{detail: %{reason: {:invalid_input, :moon_itrf_km}}}} =
             SolidEarthTideGravity.coefficient_corrections_for_bodies(tide, sun, nil)
  end

  test "the pole tide corrects the coefficient of degree two and order one" do
    tide = SolidEarthPoleTideGravity.default()
    time = ~U[2020-06-24 12:00:00Z]
    arcsecond = :math.pi() / 648_000

    assert {:ok, %SphericalHarmonicCoefficient{degree: 2, order: 1} = correction} =
             SolidEarthPoleTideGravity.coefficient_correction(tide, time, {0.2 * arcsecond, 0.4 * arcsecond})

    assert correction.c != 0.0 and correction.s != 0.0
    assert {:ok, other} = SolidEarthPoleTideGravity.coefficient_correction(tide, time, {0.0, 0.0})
    refute other == correction

    assert {:error, %PropagationError{detail: %{reason: {:invalid_input, :polar_motion}}}} =
             SolidEarthPoleTideGravity.coefficient_correction(tide, time, nil)

    assert {:error, %PropagationError{detail: %{reason: {:invalid_input, :reference_radius_km}}}} =
             SolidEarthPoleTideGravity.coefficient_correction(%{tide | reference_radius_km: :none}, time, {0.0, 0.0})
  end

  test "a gravity model has the coefficients of the caller" do
    {:ok, egm96} = SphericalHarmonicGravity.egm96_truncated(4, 4)

    coefficients =
      for degree <- 2..4, order <- 0..degree do
        {:ok, coefficient} = SphericalHarmonicGravity.coefficient_at(egm96, degree, order, 0.0)
        coefficient
      end

    field = [
      mu_km3_s2: SphericalHarmonicGravity.mu_km3_s2(egm96),
      reference_radius_km: SphericalHarmonicGravity.reference_radius_km(egm96),
      degree: 4,
      order: 4,
      tide_system: SphericalHarmonicGravity.tide_system(egm96)
    ]

    table = Enum.map_join(coefficients, "\n", &"#{&1.degree} #{&1.order} #{&1.c} #{&1.s}")
    position = {6900.0, 500.0, -1200.0}
    potential = SphericalHarmonicGravity.body_fixed_potential_km2_s2(egm96, position)
    assert {:ok, _} = potential

    for {:ok, model} <- [
          SphericalHarmonicGravity.from_normalized_coefficients(coefficients, field),
          SphericalHarmonicGravity.from_normalized_ascii_table(table, field)
        ] do
      assert SphericalHarmonicGravity.body_fixed_potential_km2_s2(model, position) === potential
    end

    from = &SphericalHarmonicGravity.from_normalized_coefficients/2

    for key <- Keyword.keys(field) do
      assert {:error, %PropagationError{detail: %{reason: {:missing_field, ^key}}}} =
               from.(coefficients, Keyword.delete(field, key))
    end

    assert {:error, %PropagationError{detail: %{reason: {:invalid_input, :degree}}}} =
             from.(coefficients, Keyword.put(field, :degree, 65_540))

    broken = [%{hd(coefficients) | order: 65_536}]
    assert {:error, %PropagationError{kind: :invalid_input}} = from.(broken, field)
    assert {:error, %PropagationError{}} = SphericalHarmonicGravity.from_normalized_ascii_table("2 0 x 0", field)

    assert {:ok, earth} = SphericalHarmonicGravity.earth_egm96_truncated(4, 4)
    assert SphericalHarmonicGravity.max_degree(earth) == 4

    for function <- [&SphericalHarmonicGravity.egm96_truncated/2, &SphericalHarmonicGravity.earth_egm96_truncated/2] do
      assert {:error, %PropagationError{detail: %{reason: {:invalid_input, :degree}}}} = function.(65_538, 0)
      assert {:error, %PropagationError{detail: %{reason: {:invalid_input, :order}}}} = function.(2, -1)
    end
  end

  test "a state derivative is the velocity and the acceleration" do
    {_epoch, _position, velocity} = @state
    {:ok, acceleration} = Forces.acceleration(:two_body, @state)
    assert Forces.state_derivative(:two_body, @state) === {:ok, {velocity, acceleration}}
    assert {:error, %PropagationError{}} = Forces.state_derivative(:other, @state)
  end

  test "difference quotients of a model and of a function agree" do
    from_model = Forces.difference_quotient_partials(:two_body, [], @state)
    assert {:ok, %Forces.AccelerationPartials{} = quotients} = from_model

    function = fn state ->
      {:ok, acceleration} = Forces.acceleration(:two_body, state)
      acceleration
    end

    assert Forces.difference_quotient_partials(function, [], @state) === from_model
    {:ok, exact} = Forces.acceleration_partials(:two_body, [], @state)

    for {row, exact_row} <- Enum.zip(quotients.wrt_position, exact.wrt_position),
        {value, exact_value} <- Enum.zip(Tuple.to_list(row), Tuple.to_list(exact_row)) do
      assert_in_delta value, exact_value, 1.0e-12
    end

    assert {:error, %PropagationError{kind: :invalid_input}} =
             Forces.difference_quotient_partials(function, [1.0], @state)

    assert_raise ArgumentError, ~r/the acceleration \{x, y, z\}, got: :none/, fn ->
      Forces.difference_quotient_partials(fn _state -> :none end, [], @state)
    end
  end
end

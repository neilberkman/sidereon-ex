defmodule Sidereon.GeofenceTest do
  use ExUnit.Case, async: true

  alias Sidereon.Geofence
  alias Sidereon.Test.CoreGolden

  @vertices [
    {37.0, -122.0},
    {37.0, -121.99},
    {37.01, -121.99},
    {37.01, -122.0}
  ]
  @inside {37.005, -121.995}
  @outside {37.02, -121.995}
  @near_south_boundary {37.00002, -121.995}
  @uncertainty {:enu_covariance_m2,
                [
                  [25.0, 0.0, 0.0],
                  [0.0, 25.0, 0.0],
                  [0.0, 0.0, 1.0]
                ]}

  setup do
    {:ok, fence} = Geofence.new(@vertices)
    {:ok, fence: fence}
  end

  test "constructs a fence and returns typed construction errors", %{fence: fence} do
    assert fence.vertices == [
             {37.0, -122.0, 0.0},
             {37.0, -121.99, 0.0},
             {37.01, -121.99, 0.0},
             {37.01, -122.0, 0.0}
           ]

    assert {:error, :too_few_vertices} = Geofence.new([{0.0, 0.0}, {0.0, 1.0}])
  end

  test "pins core containment and signed boundary distance", %{fence: fence} do
    expected = CoreGolden.load("defaults.json")["geodesy"]
    assert {:ok, true} = Geofence.containment(fence, @inside)
    assert {:ok, false} = Geofence.containment(fence, @outside)

    assert {:ok, inside_distance_m} = Geofence.distance_to_boundary(fence, @inside)
    assert {:ok, outside_distance_m} = Geofence.distance_to_boundary(fence, @outside)

    assert [inside_distance_m, outside_distance_m] === CoreGolden.f(expected["boundary_m"])
  end

  test "pins uncertainty-aware containment probability with selectable methods", %{fence: fence} do
    assert {:ok, boundary_normal} =
             Geofence.containment_probability(fence, @near_south_boundary, @uncertainty)

    assert {:ok, planar} =
             Geofence.containment_probability(fence, @near_south_boundary, @uncertainty, method: :planar_quadrature)

    expected = CoreGolden.load("defaults.json")["geodesy"]
    assert [boundary_normal, planar] === CoreGolden.f(expected["probability"])

    assert {:error, :invalid_probability_method} =
             Geofence.containment_probability(fence, @near_south_boundary, @uncertainty, method: :unknown)
  end

  test "pins boolean and probabilistic crossing events", %{fence: fence} do
    assert {:ok, [entered, left]} = Geofence.crossing(fence, [@outside, @inside, @outside])
    assert entered.sample_index == 1
    assert entered.kind == :entered
    assert entered.inside_probability == 1.0
    assert left.sample_index == 2
    assert left.kind == :left
    assert left.inside_probability == 0.0

    assert {:ok, [entered_probability, left_probability]} =
             Geofence.crossing_probability(
               fence,
               [{@outside, @uncertainty}, {@inside, @uncertainty}, {@outside, @uncertainty}],
               hysteresis: [enter_confidence: 0.7, leave_confidence: 0.7]
             )

    samples = [{@outside, @uncertainty}, {@inside, @uncertainty}, {@outside, @uncertainty}]
    crossing = &Geofence.crossing_probability(fence, samples, hysteresis: &1)
    assert {:ok, [_ | _]} = plain = crossing.([])
    assert crossing.(enter_confidence: nil, leave_confidence: nil) == plain
    assert crossing.(enter: 0.7) == {:error, {:invalid_option, :enter}}

    assert entered_probability.sample_index == 1
    assert entered_probability.kind == :entered
    assert entered_probability.inside_probability == 1.0
    assert left_probability.sample_index == 2
    assert left_probability.kind == :left
    assert left_probability.inside_probability == 0.0
  end

  test "the planar distance answers where the plane stands for the ellipsoid", %{fence: fence} do
    assert Geofence.edge_count(fence) == length(@vertices)
    assert Geofence.planar_fast_path_applies(fence, @inside) == {:ok, true}
    {:ok, exact} = Geofence.distance_to_boundary(fence, @inside)
    assert {:ok, planar} = Geofence.distance_to_boundary_planar_fast(fence, @inside)
    assert_in_delta planar, exact, 1.0e-3

    far = {-37.0, 58.0}
    assert Geofence.planar_fast_path_applies(fence, far) == {:ok, false}
    assert Geofence.distance_to_boundary_planar_fast(fence, far) == {:ok, nil}
    assert {:error, {:invalid_position, :none}} = Geofence.planar_fast_path_applies(fence, :none)
    assert {:error, {:invalid_position, :none}} = Geofence.distance_to_boundary_planar_fast(fence, :none)
  end
end

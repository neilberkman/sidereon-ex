defmodule Sidereon.Propagator.EcksteinHechlerTermsTest do
  use ExUnit.Case, async: true

  alias Sidereon.Propagator.Analytic
  alias Sidereon.Propagator.Analytic.{EcksteinHechlerPropagator, MeanConversionOptions, ZonalHarmonics}
  alias Sidereon.Test.CoreGolden

  defp golden, do: CoreGolden.load("astro_47.json")["eckstein_hechler"]

  defp assert_same_bits(actual, expected_hex), do: assert(CoreGolden.bits(actual) == CoreGolden.bits(expected_hex))

  defp assert_vec3_bits({x, y, z}, expected_hexes) do
    Enum.zip([x, y, z], expected_hexes)
    |> Enum.each(fn {a, e} -> assert_same_bits(a, e) end)
  end

  test "Eckstein-Hechler Orekit vs Published coefficient variants match core bit-for-bit" do
    ref = golden()
    gravity = ZonalHarmonics.earth()
    opts = MeanConversionOptions.eckstein_hechler_default()
    state = {0.0, {6_978.0, 120.0, 50.0}, {-0.2, 5.1, 5.6}}

    assert {:ok, mean_default} = Analytic.eckstein_hechler_mean_elements(state, gravity, opts)
    assert {:ok, mean_orekit} = Analytic.eckstein_hechler_mean_elements_with_terms(state, gravity, opts, :orekit)
    assert {:ok, mean_published} = Analytic.eckstein_hechler_mean_elements_with_terms(state, gravity, opts, :published)

    assert mean_default == mean_published

    assert Analytic.eckstein_hechler_osculating_elements(mean_published.elements, gravity) ==
             Analytic.eckstein_hechler_osculating_elements_with_terms(mean_published.elements, gravity, :published)

    assert {:ok, unstated} = EcksteinHechlerPropagator.new(state, gravity, opts)
    assert EcksteinHechlerPropagator.terms(unstated) == :published
    assert {:ok, unstated} = EcksteinHechlerPropagator.from_mean_elements(0.0, mean_published.elements, gravity)
    assert EcksteinHechlerPropagator.terms(unstated) == :published
    assert_same_bits(mean_orekit.elements.mean_latitude_argument_rad, ref["mean_orekit_mlat"])
    assert_same_bits(mean_published.elements.mean_latitude_argument_rad, ref["mean_published_mlat"])
    assert mean_orekit.elements.mean_latitude_argument_rad != mean_published.elements.mean_latitude_argument_rad

    assert {:ok, osc_orekit} =
             Analytic.eckstein_hechler_osculating_elements_with_terms(mean_published.elements, gravity, :orekit)

    assert {:ok, osc_published} =
             Analytic.eckstein_hechler_osculating_elements_with_terms(mean_published.elements, gravity, :published)

    assert_same_bits(osc_orekit.mean_latitude_argument_rad, ref["osc_orekit_mlat"])
    assert_same_bits(osc_published.mean_latitude_argument_rad, ref["osc_published_mlat"])

    assert {:ok, prop_orekit} = EcksteinHechlerPropagator.new_with_terms(state, gravity, opts, :orekit)
    assert {:ok, prop_published} = EcksteinHechlerPropagator.new_with_terms(state, gravity, opts, :published)
    assert EcksteinHechlerPropagator.terms(prop_orekit) == :orekit
    assert EcksteinHechlerPropagator.terms(prop_published) == :published

    assert {:ok, {5_400.0, pos_o, vel_o}} = EcksteinHechlerPropagator.propagate(prop_orekit, 5_400.0)
    assert_vec3_bits(pos_o, ref["prop_orekit_pos"])
    assert_vec3_bits(vel_o, ref["prop_orekit_vel"])

    assert {:ok, {5_400.0, pos_p, vel_p}} = EcksteinHechlerPropagator.propagate(prop_published, 5_400.0)
    assert_vec3_bits(pos_p, ref["prop_published_pos"])
    assert_vec3_bits(vel_p, ref["prop_published_vel"])

    assert {:ok, prop_from_mean} =
             EcksteinHechlerPropagator.from_mean_elements_with_terms(0.0, mean_published.elements, gravity, :published)

    assert EcksteinHechlerPropagator.terms(prop_from_mean) == :published
    assert {:ok, {5_400.0, pos_fm, _}} = EcksteinHechlerPropagator.propagate(prop_from_mean, 5_400.0)
    assert_vec3_bits(pos_fm, ref["prop_from_mean_pub_pos"])
  end
end

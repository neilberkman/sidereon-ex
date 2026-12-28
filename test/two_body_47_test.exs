defmodule Sidereon.TwoBody47Test do
  @moduledoc """
  Two-body conversions, initial orbits, Lambert transfers and the atmosphere
  against the engine by bits, and the refusals outside their input range.
  """
  use ExUnit.Case, async: true

  alias Sidereon.Astro.Anomaly
  alias Sidereon.Astro.Equinoctial
  alias Sidereon.Astro.Equinoctial.{EquinoctialElements, ModifiedEquinoctialElements}
  alias Sidereon.Atmosphere
  alias Sidereon.IOD
  alias Sidereon.Lambert
  alias Sidereon.OrbitalElements
  alias Sidereon.Test.CoreGolden

  @r {7000.0, 100.0, 200.0}
  @v {0.1, 7.4, 1.0}
  @angles [:raan, :argp, :nu, :arglat, :truelon, :lonper]

  setup_all do
    {:ok, golden: CoreGolden.load("two_body_47.json")}
  end

  defp assert_bits(actual, expected, label) when is_list(actual) do
    assert Enum.map(actual, &CoreGolden.bits/1) === Enum.map(expected, &CoreGolden.bits/1), label
  end

  defp assert_coe(%OrbitalElements{} = coe, expected, label) do
    assert Atom.to_string(coe.orbit_type) === expected["orbit_type"], label

    for field <- [:p, :a, :ecc, :incl | @angles] do
      want = CoreGolden.f(expected[Atom.to_string(field)])
      assert Map.fetch!(coe, field) === want, "#{label} #{field}"
    end
  end

  defp eq_list(%EquinoctialElements{} = e), do: [e.a, e.h, e.k, e.p, e.q, e.lambda]
  defp mee_list(%ModifiedEquinoctialElements{} = e), do: [e.p, e.f, e.g, e.h, e.k, e.l]

  defp assert_state(%{position_km: r, velocity_km_s: v}, [want_r, want_v], label) do
    assert_bits(Tuple.to_list(r) ++ Tuple.to_list(v), want_r ++ want_v, label)
  end

  test "anomaly conversions equal the engine on every conic", %{golden: g} do
    assert length(g["anomalies"]) == 42

    for [name, value, ecc, expected] <- g["anomalies"] do
      args = [CoreGolden.f(value), CoreGolden.f(ecc)]
      assert {:ok, result} = apply(Anomaly, String.to_existing_atom(name), args)
      assert_bits([result], [expected], "#{name} #{inspect(args)}")
    end

    for [mean, ecc, anomaly, iterations] <- g["kepler"] do
      assert {:ok, solution} = Anomaly.solve_kepler(CoreGolden.f(mean), CoreGolden.f(ecc))
      assert_bits([solution.anomaly], [anomaly], "solve_kepler")
      assert solution.iterations === iterations
    end
  end

  test "element conversions and Kepler propagation equal the engine", %{golden: g} do
    for s <- g["states"] do
      r = CoreGolden.tuple3(s["r"])
      v = CoreGolden.tuple3(s["v"])
      factor = String.to_existing_atom(s["factor"])
      mu = OrbitalElements.mu_earth()

      assert {:ok, coe} = OrbitalElements.rv2coe(r, v)
      assert_coe(coe, s["rv2coe"], "rv2coe")
      assert {:ok, later} = Anomaly.propagate_kepler(coe, 1234.5)
      assert_coe(later, s["propagate_kepler"], "propagate_kepler")

      assert {:ok, eq} = Equinoctial.rv2eq(r, v, mu, factor)
      assert {:ok, mee} = Equinoctial.rv2mee(r, v, mu, factor)
      assert_bits(eq_list(eq), s["rv2eq"], "rv2eq")
      assert_bits(mee_list(mee), s["rv2mee"], "rv2mee")

      assert {:ok, from_coe} = Equinoctial.coe2eq(coe, factor)
      assert_bits(eq_list(from_coe), s["coe2eq"], "coe2eq")
      assert {:ok, from_coe} = Equinoctial.coe2mee(coe, factor)
      assert_bits(mee_list(from_coe), s["coe2mee"], "coe2mee")

      assert {:ok, back} = Equinoctial.eq2coe(eq)
      assert_coe(back, s["eq2coe"], "eq2coe")
      assert {:ok, back} = Equinoctial.mee2coe(mee)
      assert_coe(back, s["mee2coe"], "mee2coe")

      assert {:ok, state} = Equinoctial.eq2rv(eq)
      assert_state(state, s["eq2rv"], "eq2rv")
      assert {:ok, state} = Equinoctial.mee2rv(mee)
      assert_state(state, s["mee2rv"], "mee2rv")

      assert {:ok, converted} = Equinoctial.eq2mee(eq)
      assert_bits(mee_list(converted), s["eq2mee"], "eq2mee")
      assert {:ok, converted} = Equinoctial.mee2eq(mee)
      assert_bits(eq_list(converted), s["mee2eq"], "mee2eq")
    end
  end

  test "Gibbs, Herrick-Gibbs and Lambert velocities equal the engine", %{golden: g} do
    {v2, _, _, _} =
      IOD.gibbs({0.0, 0.0, 6378.1363}, {0.0, -4464.696, -5102.509}, {0.0, 5740.323, 3189.068})

    assert_bits(Tuple.to_list(v2), g["gibbs_v2"], "gibbs")

    {v2, _, _, _} =
      IOD.hgibbs(
        {3419.85564, 6019.82602, 2784.60022},
        {2935.91195, 6326.18324, 2660.59584},
        {2434.95202, 6597.38674, 2521.52311},
        0.0,
        (60.0 + 16.48) / 86_400.0,
        (120.0 + 33.04) / 86_400.0
      )

    assert_bits(Tuple.to_list(v2), g["hgibbs_v2"], "hgibbs")

    for [dm, [start, finish]] <- g["lambert"] do
      {departure, arrival} = Lambert.solve(@r, {0.0, 8000.0, 500.0}, @v, dm, 0, 0, 3000.0)
      assert_bits(Tuple.to_list(departure), start, "departure #{dm}")
      assert_bits(Tuple.to_list(arrival), finish, "arrival #{dm}")
    end
  end

  test "the atmosphere returns every finite result of the engine", %{golden: g} do
    {returned, refused} =
      Enum.split_with(g["atmosphere"], fn [altitude, ap, expected] ->
        position = %{latitude: 60.0, longitude: -70.0, altitude_km: CoreGolden.f(altitude)}

        result = Atmosphere.density(position, ~U[2024-06-20 08:03:20Z], f107: 150.0, f107a: 150.0, ap: CoreGolden.f(ap))

        if expected do
          assert {:ok, %{density: density, temperature: temperature}} = result
          assert_bits([density, temperature], expected, "#{altitude} #{ap}")
        else
          assert {:error, {:nif_error, :out_of_domain}} = result
        end

        expected != nil
      end)

    assert returned != [] and refused != []

    # Refused before 4.7.0: a finite result near the surface at a strong Ap.
    assert Enum.any?(returned, fn [altitude, ap, _] ->
             CoreGolden.f(altitude) < 62.5 and CoreGolden.f(ap) > 590.0
           end)
  end

  test "element conversions refuse inputs outside their documented range" do
    mu = OrbitalElements.mu_earth()
    {rx, ry, rz} = @r
    {vx, vy, vz} = @v

    for {r, v, mu} <- [
          {{rx * 1.0e12, ry, rz}, @v, mu},
          {@r, {vx * 1.0e9, vy * 1.0e9, vz * 1.0e9}, mu},
          {@r, @v, 1.0e16},
          # Position and velocity on one line
          {@r, {rx * 1.0e-3, ry * 1.0e-3, rz * 1.0e-3}, mu}
        ] do
      assert {:error, {:orbital_elements, _kind, nil}} = OrbitalElements.rv2coe(r, v, mu)
      assert {:error, :invalid_input} = Equinoctial.rv2eq(r, v, mu)
      assert {:error, :invalid_input} = Equinoctial.rv2mee(r, v, mu)
    end

    {:ok, coe} = OrbitalElements.rv2coe(@r, @v)
    hyperbola = %{coe | ecc: 1.5, a: coe.p / (1.0 - 1.5 * 1.5), nu: 3.0}

    for bad <- [hyperbola, %{coe | nu: 1.0e10}] do
      assert {:error, {:orbital_elements, :degenerate_orbit, nil}} = OrbitalElements.coe2rv(bad)
      assert {:error, :invalid_input} = Equinoctial.coe2eq(bad)
      assert {:error, :invalid_input} = Equinoctial.coe2mee(bad)
    end

    assert {:error, :invalid_input} = Anomaly.propagate_kepler(coe, 1.0e16)
  end

  test "open orbits are limited by the asymptote, not by turns" do
    {:ok, ellipse} = OrbitalElements.rv2coe(@r, @v)
    hyperbola = %{ellipse | ecc: 1.5, a: ellipse.p / (1.0 - 1.5 * 1.5), nu: 1.0}
    turn = 2.0 * :math.pi()

    # Whole turns are accepted
    for coe <- [hyperbola, %{hyperbola | nu: 1.0 + turn}, %{hyperbola | nu: 1.0 - 2 * turn}] do
      assert {:ok, %{position_km: {x, y, z}}} = OrbitalElements.coe2rv(coe)
      assert_in_delta :math.sqrt(x * x + y * y + z * z), coe.p / (1.0 + 1.5 * :math.cos(1.0)), 1.0e-8
      assert {:ok, _} = Equinoctial.coe2eq(coe)
      assert {:ok, _} = Equinoctial.coe2mee(coe)
      assert {:ok, _} = Anomaly.propagate_kepler(coe, 60.0)
      assert {:ok, _} = Anomaly.true_to_mean(coe.nu, coe.ecc)
    end

    # A radius above 1.0e9 semi-latus recta, short of the asymptote
    far = %{hyperbola | nu: :math.acos(-1.0 / 1.5) - 1.0e-10}
    assert {:ok, _} = OrbitalElements.coe2rv(far)
    assert {:ok, mee} = Equinoctial.coe2mee(far)
    assert {:ok, _} = Equinoctial.mee2rv(mee)
    assert {:ok, _} = Equinoctial.mee2coe(mee)
    assert {:ok, _} = Equinoctial.mee2eq(mee)
    assert {:ok, _} = Equinoctial.coe2eq(far)
    assert {:ok, _} = Anomaly.propagate_kepler(far, 60.0)
    assert {:ok, _} = Anomaly.true_to_eccentric(far.nu, far.ecc)
    assert {:ok, _} = Anomaly.true_to_mean(far.nu, far.ecc)

    # Beyond it
    beyond = %{far | nu: far.nu + 1.0e-9}
    assert {:error, _} = Equinoctial.coe2eq(beyond)
    assert {:error, _} = Anomaly.propagate_kepler(beyond, 60.0)
    assert {:error, _} = Anomaly.true_to_eccentric(beyond.nu, beyond.ecc)
    assert {:error, _} = Anomaly.true_to_mean(beyond.nu, beyond.ecc)
  end

  test "circular types refuse an eccentricity and long axes are accepted" do
    {:ok, coe} = OrbitalElements.rv2coe(@r, @v)
    circular = %{coe | orbit_type: :circular_inclined, arglat: 0.3}

    assert {:ok, _} = OrbitalElements.coe2rv(%{circular | ecc: 9.0e-11})
    assert {:error, {:orbital_elements, :degenerate_orbit, nil}} = OrbitalElements.coe2rv(%{circular | ecc: 1.0e-10})
    assert {:error, :invalid_input} = Equinoctial.coe2eq(%{circular | ecc: 1.0e-10})
    assert {:error, :invalid_input} = Equinoctial.coe2mee(%{circular | ecc: 1.0e-10})

    eq = %EquinoctialElements{
      a: 1.0e20,
      h: 0.0,
      k: 1.0 - 1.0e-8,
      p: 0.1,
      q: 0.0,
      lambda: 0.5,
      retrograde: :prograde
    }

    assert {:ok, _} = Equinoctial.eq2coe(eq)
    assert {:error, :invalid_input} = Equinoctial.eq2coe(%{eq | a: 2.0e25})
  end

  test "states next to the escape energy keep a finite semi-major axis" do
    speed = :math.sqrt(2.0 * OrbitalElements.mu_earth() / 7000.0)

    # An energy within 1.0e-10 km^2/s^2 of zero, on both sides
    for {factor, sign} <- [{1.0 - 5.0e-14, 1.0}, {1.0 + 5.0e-14, -1.0}] do
      assert {:ok, coe} = OrbitalElements.rv2coe({7000.0, 0.0, 0.0}, {0.0, speed * factor, 0.0})
      assert coe.a * sign > 1.0e15
    end

    # An energy of exactly zero
    assert {:ok, %{a: :infinity, p: 4.0, ecc: 1.0} = parabola} =
             OrbitalElements.rv2coe({2.0, 0.0, 0.0}, {0.0, 1.0, 0.0}, 1.0)

    assert {:ok, %{position_km: {x, _, _}}} = OrbitalElements.coe2rv(parabola, 1.0)
    assert_in_delta x, 2.0, 1.0e-12
    assert {:ok, %{a: :infinity, p: 4.0} = later} = Anomaly.propagate_kepler(parabola, 1.0, 1.0)
    assert later.nu > 0.0
    assert {:ok, %{p: 4.0}} = Equinoctial.coe2mee(parabola)
    assert {:error, :invalid_input} = Equinoctial.coe2eq(parabola)
  end

  test "anomaly conversions refuse inputs outside their documented range" do
    for {name, value, ecc} <- [
          {:mean_to_eccentric, 1.0e10, 0.1},
          {:mean_to_eccentric, 1.0e61, 2.0},
          {:mean_to_true, 1.0, 1.0e7},
          {:solve_kepler, 1.0e10, 0.1},
          {:eccentric_to_mean, 1.0e10, 0.1},
          {:eccentric_to_mean, 141.0, 2.0},
          {:eccentric_to_true, 1.0e21, 1.0},
          {:true_to_eccentric, 3.0, 2.0},
          {:true_to_mean, 1.0e10, 0.1},
          {:true_to_mean, 3.0, 2.0}
        ] do
      assert {:error, :invalid_input} = apply(Anomaly, name, [value, ecc]), "#{name} #{value} #{ecc}"
    end
  end

  test "equinoctial conversions refuse the inclination pole of their factor" do
    mee = %ModifiedEquinoctialElements{p: 7000.0, f: 0.01, g: 0.0, h: 1.0e20, k: 0.0, l: 0.5, retrograde: :prograde}
    eq = %EquinoctialElements{a: 7000.0, h: 0.0, k: 0.01, p: 1.0e20, q: 0.0, lambda: 0.5, retrograde: :prograde}

    assert {:error, :invalid_input} = Equinoctial.mee2coe(mee)
    assert {:error, :invalid_input} = Equinoctial.mee2eq(mee)
    assert {:error, :invalid_input} = Equinoctial.mee2rv(mee)
    assert {:error, :invalid_input} = Equinoctial.eq2coe(eq)
    assert {:error, :invalid_input} = Equinoctial.eq2mee(eq)
    assert {:error, :invalid_input} = Equinoctial.eq2rv(eq)
    assert {:error, :invalid_input} = Equinoctial.eq2rv(%{eq | p: 0.0}, -1.0)
    assert {:error, :invalid_input} = Equinoctial.mee2rv(%{mee | h: 0.0}, -1.0)
    assert_raise ArgumentError, fn -> Equinoctial.eq2rv!(eq) end
  end

  test "initial orbits and Lambert refuse inputs outside their documented range" do
    far = {7.0e15, 100.0, 200.0}
    r2 = {0.0, 8000.0, 500.0}
    parallel = {14_000.0, 200.0, 400.0}

    assert {:error, {_, _}} = Lambert.solve(@r, far, @v, 0, 0, 0, 3000.0)
    assert {:error, {:degenerate_geometry, _}} = Lambert.solve(@r, parallel, @v, 0, 0, 0, 3000.0)
    assert {:error, {_, _}} = Lambert.solve(@r, r2, @v, 0, 0, 0, 1.0e16)

    assert {:error, {:iod_error, _, _}} = IOD.gibbs(@r, far, r2)
    assert {:error, {:iod_error, :orbit_not_possible, _}} = IOD.gibbs(@r, parallel, r2)
    assert {:error, {:iod_error, :collinear_vectors, _}} = IOD.gibbs(r2, @r, parallel)
    assert {:error, {:iod_error, _, _}} = IOD.hgibbs(@r, r2, parallel, 0.0, 1.0e12, 2.0e12)
  end

  test "the semi-major axis of a parabola is infinite" do
    assert {:ok, mee} = Equinoctial.rv2mee({2.0, 0.0, 0.0}, {0.0, 1.0, 0.0}, 1.0)
    assert {:ok, %{a: :infinity, p: 4.0} = coe} = Equinoctial.mee2coe(mee)
    assert Equinoctial.mee2coe!(mee) === coe
    assert {:error, :invalid_input} = Equinoctial.mee2eq(mee)
    assert {:ok, %{position_km: {2.0, 0.0, +0.0}}} = Equinoctial.mee2rv(mee, 1.0)
  end
end

defmodule Sidereon.GNSS.ReducedOrbitTest do
  use ExUnit.Case, async: true

  alias Sidereon.Coordinates
  alias Sidereon.GNSS.ReducedOrbit
  alias Sidereon.GNSS.SP3
  alias Sidereon.Test.CoreGolden

  @sp3_path Path.join(__DIR__, "fixtures/sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3")
  @sat "E01"
  @gps "G21"
  @t0 ~N[2020-06-24 00:00:00]

  setup_all do
    sp3 = SP3.load!(@sp3_path)
    golden = CoreGolden.load("reference_models.json")["fits_and_reduced_orbit"]["reduced_orbit_sp3"]
    {:ok, sp3: sp3, samples: samples(sp3, @sat, @t0, 0..24, 900), golden: golden}
  end

  describe "fit/2" do
    test "fits ECEF samples through the native model", %{samples: samples, golden: golden} do
      assert {:ok, model} = ReducedOrbit.fit(samples, time_scale: "GPST")
      assert model.model == "circular_secular"
      assert model.time_scale == "GPST"
      assert model.fit.source == "samples"
      assert model.fit.requested == length(samples)
      assert model.fit.n_samples == length(samples)
      assert_fit(model, golden["circular"])
    end

    test "supports the eccentric model", %{sp3: sp3, golden: golden} do
      samples = samples(sp3, @gps, @t0, 0..24, 900)

      assert {:ok, model} =
               ReducedOrbit.fit(samples, time_scale: "GPST", model: :eccentric_secular)

      assert model.model == "eccentric_secular"
      assert_fit(model, golden["eccentric"])
    end

    test "returns tagged errors for invalid inputs" do
      assert {:error, {:too_few_samples, 3, 4}} =
               ReducedOrbit.fit(for(k <- 0..2, do: {NaiveDateTime.add(@t0, k, :second), {1, 2, 3}}))

      assert {:error, {:unsupported_source_frame, :gcrs}} =
               ReducedOrbit.fit([{@t0, {1.0, 2.0, 3.0}}], frame: :gcrs)

      assert {:error, {:unsupported_time_scale, "NOPE"}} =
               ReducedOrbit.fit([{@t0, {1.0, 2.0, 3.0}}], time_scale: "NOPE")

      assert {:error, {:unsupported_model, :bad}} =
               ReducedOrbit.fit([{@t0, {1.0, 2.0, 3.0}}], model: :bad)
    end

    test "distinguishes singular planes, ambiguous nodes, and UT1 coverage" do
      epochs = for k <- 0..3, do: NaiveDateTime.add(@t0, k * 900, :second)

      assert {:error, :singular_plane_fit} =
               ReducedOrbit.fit(Enum.map(epochs, &{&1, {0.0, 0.0, 0.0}}))

      equatorial =
        Enum.zip_with(
          epochs,
          [{7000.0, 0.0, 0.0}, {0.0, 7000.0, 0.0}, {-7000.0, 0.0, 0.0}, {0.0, -7000.0, 0.0}],
          fn epoch, position ->
            utc = DateTime.from_naive!(epoch, "Etc/UTC")
            {x, y, z} = Coordinates.gcrs_to_itrs(%{position: position}, utc)
            {epoch, {x * 1000.0, y * 1000.0, z * 1000.0}}
          end
        )

      assert {:error, :raan_ambiguous} = ReducedOrbit.fit(equatorial)

      old_samples =
        for k <- 0..3 do
          {NaiveDateTime.add(~N[1900-01-01 00:00:00], k * 900, :second), {7_000_000.0, 0.0, 0.0}}
        end

      assert {:error, :invalid_input} = ReducedOrbit.fit(old_samples)

      assert {:error, {:ut1_outside_coverage, :before_coverage}} =
               ReducedOrbit.fit(old_samples, time_scale: "TDB")
    end
  end

  describe "evaluation" do
    setup %{samples: samples} do
      {:ok, model} = ReducedOrbit.fit(samples, time_scale: "GPST")
      {:ok, model: model}
    end

    test "position/3 evaluates the fitted model", %{sp3: sp3, model: model} do
      query = NaiveDateTime.add(@t0, 5400, :second)
      {:ok, truth} = SP3.position(sp3, @sat, query)
      assert {:ok, pos} = ReducedOrbit.position(model, query)

      assert distance(pos, truth) < 10_000.0
    end

    test "position_velocity/3 returns inertial speed", %{model: model} do
      query = NaiveDateTime.add(@t0, 5400, :second)
      assert {:ok, %{position: p, velocity: v}} = ReducedOrbit.position_velocity(model, query, frame: :gcrs)

      assert_in_delta radius(p), model.a_m, 1.0
      speed = :math.sqrt(v.vx_m_s ** 2 + v.vy_m_s ** 2 + v.vz_m_s ** 2)
      assert_in_delta speed, model.a_m * model.mean_motion_rad_s, 1.0
    end

    test "drift/3 compares against provided truth samples", %{samples: samples, model: model} do
      assert {:ok, drift} = ReducedOrbit.drift(model, samples, threshold_m: 100_000.0)
      assert drift.used == length(samples)
      assert drift.requested == length(samples)
      assert drift.max_m < 10_000.0
      assert drift.threshold_horizon == nil

      assert {:error, :invalid_threshold} = ReducedOrbit.drift(model, samples, threshold_m: -1.0)
    end
  end

  describe "sources" do
    @line1 "1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993"
    @line2 "2 25544  51.6414 295.8524 0003435 262.6267 204.2868 15.54005638121106"

    setup do
      {:ok, elements} = Sidereon.parse_tle(@line1, @line2)
      {:ok, elements: elements}
    end

    test "a fit to a product is the fit to its samples", %{sp3: sp3} do
      sampling = [window: {@t0, NaiveDateTime.add(@t0, 6 * 3600, :second)}, cadence_s: 900]

      assert {:ok, %{time_scale: "GPST", degraded: nil, steps: steps}} =
               ReducedOrbit.sample_source({sp3, @sat}, sampling)

      assert length(steps) == 25
      samples = for %{epoch: epoch, position: {_, _, _} = position, error: nil} <- steps, do: {epoch, position}

      assert {:ok, from_samples} = ReducedOrbit.fit(samples, time_scale: "GPST")
      assert {:ok, from_source} = ReducedOrbit.fit_source({sp3, @sat}, sampling)
      assert from_source.fit.source == "sp3"
      assert from_source.fit.requested == 25
      assert %{from_source | fit: nil} == %{from_samples | fit: nil}
      assert from_source.fit.rms_m == from_samples.fit.rms_m

      assert {:ok, drift} = ReducedOrbit.drift(from_samples, samples, threshold_m: 1.0)
      assert ReducedOrbit.drift_source(from_samples, {sp3, @sat}, [threshold_m: 1.0] ++ sampling) == {:ok, drift}
    end

    test "an element set is a source in UTC", %{elements: elements, samples: samples} do
      sampling = [window: {~N[2018-07-03 20:00:00], ~N[2018-07-03 21:00:00]}, cadence_s: 300]
      assert {:ok, model} = ReducedOrbit.fit_source(elements, sampling)
      assert model.time_scale == "UTC"
      assert {:ok, %{used: 13, degraded: nil}} = ReducedOrbit.drift_source(model, elements, sampling)

      # The epochs of the model are GPS time, those of the element set UTC.
      {:ok, gps} = ReducedOrbit.fit(samples, time_scale: "GPST")

      assert ReducedOrbit.drift_source(gps, elements, sampling) ==
               {:error, {:time_scale_mismatch, "GPST", "UTC"}}
    end

    test "a step without a position is named and ends a fit", %{sp3: sp3} do
      sampling = [window: {@t0, NaiveDateTime.add(@t0, 5400, :second)}, cadence_s: 900]
      assert {:ok, %{steps: steps}} = ReducedOrbit.sample_source({sp3, "G99"}, sampling)
      assert Enum.all?(steps, &match?(%{position: nil, error: {:no_position, _}}, &1))
      assert ReducedOrbit.fit_source({sp3, "G99"}, sampling) == {:error, {:too_few_samples, 0, 4}}

      # The window ends after the product.
      beyond = [
        window: {NaiveDateTime.add(@t0, 85_500, :second), NaiveDateTime.add(@t0, 97_200, :second)},
        cadence_s: 900
      ]

      assert {:error, {:invalid_input, "source", _reason}} = ReducedOrbit.fit_source({sp3, @sat}, beyond)
    end

    test "the window, the step and the limit are checked", %{sp3: sp3} do
      window = {@t0, NaiveDateTime.add(@t0, 5400, :second)}
      source = {sp3, @sat}
      assert ReducedOrbit.fit_source(source, cadence_s: 900) == {:error, {:missing_field, :window}}
      assert ReducedOrbit.fit_source(source, window: window) == {:error, {:missing_field, :cadence_s}}

      assert ReducedOrbit.fit_source(source, window: window, cadence_s: 900, max_steps: 0) ==
               {:error, {:invalid_option, :max_steps}}

      assert {:error, :invalid_cadence} =
               ReducedOrbit.fit_source(source, window: window, cadence_s: 900, max_steps: 5)

      assert ReducedOrbit.fit_source(source, window: window, cadence_s: 900, opsmode: :afspc) ==
               {:error, {:unsupported_option, :opsmode}}

      assert ReducedOrbit.fit_source(:nothing, window: window, cadence_s: 900) == {:error, :invalid_source}
    end

    test "the relaxed rule works outside the table of UT1 and names the side" do
      # The positions of a circle in the inertial frame would need the table; any
      # samples in a plane show the rule.
      samples =
        for k <- 0..5 do
          angle = k * 0.3

          {NaiveDateTime.add(~N[1900-01-01 00:00:00], k * 300, :second),
           {7.0e6 * :math.cos(angle), 5.0e6 * :math.sin(angle), 4.9e6 * :math.sin(angle)}}
        end

      assert {:error, {:ut1_outside_coverage, :before_coverage}} = ReducedOrbit.fit(samples, time_scale: "TDB")

      assert {:ok, %{fit: %{degraded: :before_coverage}} = model} =
               ReducedOrbit.fit(samples, time_scale: "TDB", validity: :permissive)

      assert {:error, {:ut1_outside_coverage, :before_coverage}} = ReducedOrbit.position(model, model.epoch)

      assert {:ok, %{degraded: :before_coverage}} =
               ReducedOrbit.position(model, model.epoch, validity: :permissive)

      assert {:ok, %{degraded: :before_coverage}} = ReducedOrbit.drift(model, samples, validity: :permissive)
      assert ReducedOrbit.fit(samples, validity: :lenient) == {:error, {:invalid_option, :validity}}
    end
  end

  defp assert_fit(model, expected) do
    elements = ReducedOrbit.elements(model)

    assert [
             elements.a_m,
             elements.e,
             elements.i_rad,
             elements.raan_rad,
             elements.raan_rate_rad_s,
             elements.raan_rate_j2_rad_s,
             elements.arg_lat_rad,
             elements.mean_motion_rad_s,
             elements.h,
             elements.k,
             elements.arg_perigee_rad
           ] === CoreGolden.f(expected["elements"])

    assert model.fit.rms_m === CoreGolden.f(expected["rms_m"])
    assert model.fit.max_m === CoreGolden.f(expected["max_m"])
    assert model.fit.n_samples === expected["n_samples"]
  end

  defp samples(sp3, sat, t0, range, cadence_s) do
    for k <- range do
      epoch = NaiveDateTime.add(t0, k * cadence_s, :second)
      {:ok, pos} = SP3.position(sp3, sat, epoch)
      {epoch, {pos.x_m, pos.y_m, pos.z_m}}
    end
  end

  defp distance(a, b) do
    :math.sqrt((a.x_m - b.x_m) ** 2 + (a.y_m - b.y_m) ** 2 + (a.z_m - b.z_m) ** 2)
  end

  defp radius(p), do: :math.sqrt(p.x_m ** 2 + p.y_m ** 2 + p.z_m ** 2)
end

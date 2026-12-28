defmodule Sidereon.FrameTimesTest do
  use ExUnit.Case, async: true

  alias Sidereon.Astro.Almanac
  alias Sidereon.Astro.Observe
  alias Sidereon.Bodies
  alias Sidereon.Coordinates
  alias Sidereon.EOP.TimeScales
  alias Sidereon.Ephemeris
  alias Sidereon.FrameCatalog
  alias Sidereon.GNSS.Time
  alias Sidereon.Iers2010EarthOrientationProvider.EarthOrientation
  alias Sidereon.Iers2010EarthOrientationProvider.EarthOrientationHandle
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError

  @time ~U[2020-06-25 09:00:00Z]
  @before ~U[1965-01-01 00:00:00Z]
  @position {3700.0, 2015.0, 5309.0}
  @velocity {-3.7, 6.1, 0.4}
  @pole {1.0e-6, 2.0e-6}
  @station {51.4769, -0.0005, 0.046}
  @side {:ut1_outside_coverage, :before_coverage}

  @spk Path.expand("fixtures/spk", __DIR__)

  defp apply_matrix(rows, {x, y, z}), do: rows |> Enum.map(fn {a, b, c} -> a * x + b * y + c * z end) |> List.to_tuple()
  defp transposed(rows), do: rows |> Enum.map(&Tuple.to_list/1) |> Enum.zip()

  defp assert_close(actual, expected, delta) do
    for {a, e} <- Enum.zip(Tuple.to_list(actual), Tuple.to_list(expected)), do: assert_in_delta(a, e, delta)
  end

  describe "rotations at an instant" do
    test "agree with the conversions of a position" do
      {:ok, %{matrix: to_itrs, degraded: nil}} = Coordinates.rotation_matrix(:gcrs, :itrs, @time)
      {:ok, %{matrix: to_gcrs}} = Coordinates.rotation_matrix(:itrs, :gcrs, @time)
      itrs = Coordinates.gcrs_to_itrs(%{position: @position}, @time)

      assert_close(apply_matrix(to_itrs, @position), itrs, 1.0e-9)
      assert_close(apply_matrix(to_gcrs, itrs), @position, 1.0e-9)
      assert {:ok, %{position_km: ^itrs, degraded: nil}} = Coordinates.convert_position(@position, :gcrs, :itrs, @time)

      gcrs = Coordinates.itrs_to_gcrs(itrs, @time)
      assert {:ok, %{position_km: ^gcrs}} = Coordinates.convert_position(itrs, :itrs, :gcrs, @time)

      compat = Coordinates.gcrs_to_itrs(%{position: @position}, @time, skyfield_compat: true)

      assert {:ok, %{position_km: ^compat}} =
               Coordinates.convert_position(@position, :gcrs, :itrs, @time, skyfield_compat: true)
    end

    test "of the mean equator are those at a DateTime" do
      {:ok, mean} = Coordinates.gcrs_to_mean_of_date_matrix(@time)
      {:ok, back} = Coordinates.mean_of_date_to_gcrs_matrix(@time)
      assert {:ok, %{matrix: ^mean}} = Coordinates.rotation_matrix(:gcrs, :mean_of_date, @time)
      assert {:ok, %{matrix: ^back}} = Coordinates.rotation_matrix(:mean_of_date, :gcrs, @time)

      {:ok, %{matrix: mean_to_itrs}} = Coordinates.rotation_matrix(:mean_of_date, :itrs, @time, polar_motion: @pole)
      {:ok, %{matrix: to_itrs}} = Coordinates.rotation_matrix(:gcrs, :itrs, @time, polar_motion: @pole)
      assert_close(apply_matrix(mean_to_itrs, apply_matrix(mean, @position)), apply_matrix(to_itrs, @position), 1.0e-6)

      # Nutation turns the true equator against the mean one by up to about 20 arcseconds.
      {:ok, %{matrix: true_of_date}} = Coordinates.rotation_matrix(:gcrs, :true_of_date, @time)
      assert_close(apply_matrix(true_of_date, @position), apply_matrix(mean, @position), 1.0)
      refute true_of_date == mean
    end

    test "take the pole where it has an effect, and refuse it elsewhere" do
      {:ok, %{position_km: without}} = Coordinates.convert_position(@position, :gcrs, :itrs, @time)

      {:ok, %{position_km: with_pole}} =
        Coordinates.convert_position(@position, :gcrs, :itrs, @time, polar_motion: @pole)

      refute without == with_pole
      assert_close(without, with_pole, 0.05)

      {:ok, %{position_km: again}} = Coordinates.convert_position(with_pole, :itrs, :gcrs, @time, polar_motion: @pole)
      assert_close(again, @position, 1.0e-9)

      for pair <- [[:gcrs, :mean_of_date], [:mean_of_date, :gcrs], [:gcrs, :true_of_date]] do
        assert {:error, {:unsupported_option, :polar_motion}} =
                 apply(Coordinates, :rotation_matrix, pair ++ [@time, [polar_motion: @pole]])
      end

      assert {:error, {:unsupported_option, :skyfield_compat}} =
               Coordinates.convert_position(@position, :itrs, :gcrs, @time, skyfield_compat: true)

      assert {:error, {:invalid_option, :polar_motion}} =
               Coordinates.rotation_matrix(:gcrs, :itrs, @time, polar_motion: 1.0)

      assert {:error, {:unsupported_rotation, :itrs, :true_of_date}} =
               Coordinates.rotation_matrix(:itrs, :true_of_date, @time)

      assert {:error, {:unsupported_rotation, :teme, :itrs}} =
               Coordinates.convert_position(@position, :teme, :itrs, @time)
    end

    test "take time scales, an instant and a Unix time" do
      {:ok, %{time_scales: scales}} = Time.time_scales_at(@time)
      expected = Coordinates.rotation_matrix(:gcrs, :itrs, @time)
      assert Coordinates.rotation_matrix(:gcrs, :itrs, scales) == expected
      assert Coordinates.rotation_matrix(:gcrs, :itrs, {:unix_second, DateTime.to_unix(@time)}) == expected

      assert {:error, %FrameTransformError{detail: %{field: "jd_tt"}}} =
               Coordinates.rotation_matrix(:gcrs, :itrs, %{scales | jd_tt: nil})

      assert {:error, %FrameTransformError{kind: :invalid_input}} = Coordinates.rotation_matrix(:gcrs, :itrs, :now)
    end

    test "outside the UT1 table are refused or named" do
      convert = &Coordinates.convert_position(@position, :gcrs, :itrs, @before, &1)
      assert {:error, %FrameTransformError{kind: :ut1_outside_coverage}} = convert.([])
      assert {:ok, %{degraded: :before_coverage}} = convert.(validity: :permissive)
      assert {:error, {:invalid_option, :validity}} = convert.(validity: true)
    end
  end

  test "the state in TEME goes back to the same state" do
    {:ok, %{position: position, velocity: velocity, degraded: nil}} =
      Coordinates.gcrs_to_teme(%{position: @position, velocity: @velocity}, @time)

    again = Coordinates.teme_to_gcrs(%{position: position, velocity: velocity}, @time)
    assert_close(again.position, @position, 1.0e-9)
    assert_close(again.velocity, @velocity, 1.0e-12)
  end

  test "sidereal time at Greenwich turns once in a sidereal day" do
    {:ok, %{mean_rad: mean, apparent_rad: apparent, degraded: nil}} = Coordinates.sidereal_time(@time)
    # The equation of the equinoxes stays below 1.2 s of time.
    assert_in_delta mean, apparent, 1.0e-4
    {:ok, later} = Coordinates.sidereal_time(DateTime.add(@time, 86_164_091, :millisecond))
    assert_in_delta later.mean_rad, mean, 1.0e-6

    {:ok, %{time_scales: scales}} = Time.time_scales_at(@time)
    ut1_seconds = (scales.jd_ut1 - 2_451_545.0) * 86_400
    {:ok, from_seconds} = Coordinates.mean_sidereal_time_at_j2000_seconds(ut1_seconds)
    assert_in_delta :math.sin(from_seconds), :math.sin(mean), 1.0e-6
    assert {:error, %FrameTransformError{}} = Coordinates.mean_sidereal_time_at_j2000_seconds(nil)
  end

  test "the direct topocentric rotation is close to the one in the convention of Skyfield" do
    target = {4100.0, -300.0, 5400.0}
    {:ok, direct} = Coordinates.itrs_to_topocentric(target, @station)
    {:ok, skyfield} = Coordinates.itrs_to_topocentric_skyfield(target, @station)
    assert_in_delta direct.range_km, skyfield.range_km, 1.0e-6
    assert_in_delta direct.elevation, skyfield.elevation, 1.0e-6
    assert_in_delta direct.azimuth, skyfield.azimuth, 1.0e-6
  end

  test "an orientation without a provider converts positions and states" do
    {:ok, handle} = EarthOrientationHandle.at(@time, polar_motion: @pole)
    assert %EarthOrientation{ut1_degraded: nil} = orientation = EarthOrientationHandle.orientation(handle)
    {:ok, %{matrix: matrix}} = Coordinates.rotation_matrix(:gcrs, :itrs, @time, polar_motion: @pole)
    for {a, b} <- Enum.zip(orientation.gcrf_to_itrf_matrix, matrix), do: assert_close(a, b, 1.0e-12)
    assert EarthOrientationHandle.polar_motion(handle) == @pole
    {:ok, %{time_scales: scales}} = Time.time_scales_at(@time)
    assert %TimeScales{} = EarthOrientationHandle.time_scales(handle)
    assert EarthOrientationHandle.time_scales(handle).jd_tt == scales.jd_tt

    {:ok, {itrf, velocity}} = EarthOrientationHandle.gcrf_to_itrf_state_km(handle, @position, @velocity)
    assert {:ok, ^itrf} = EarthOrientationHandle.gcrf_to_itrf_position_km(handle, @position)
    # The frame turns with 7.29e-5 rad/s, which the velocity contains.
    rotated = apply_matrix(matrix, @velocity)
    assert_in_delta elem(velocity, 0) - elem(rotated, 0), 7.292115e-5 * elem(itrf, 1), 1.0e-5

    {:ok, {position, back}} = EarthOrientationHandle.itrf_to_gcrf_state_km(handle, itrf, velocity)
    assert_close(position, @position, 1.0e-9)
    assert_close(back, @velocity, 1.0e-12)
    assert {:ok, ^position} = EarthOrientationHandle.itrf_to_gcrf_position_km(handle, itrf)

    assert {:error, %FrameTransformError{kind: :ut1_outside_coverage}} = EarthOrientationHandle.at(@before)
    {:ok, outside} = EarthOrientationHandle.at(@before, validity: :permissive)
    assert EarthOrientationHandle.orientation(outside).ut1_degraded == :before_coverage
    assert {:error, %FrameTransformError{}} = EarthOrientationHandle.gcrf_to_itrf_position_km(handle, {1, 2})
  end

  describe "the Sun and the Moon" do
    test "outside the UT1 table are refused or named" do
      window = {@before, DateTime.add(@before, 86_400)}
      {from, until} = window

      for call <- [
            &Bodies.sun_az_el(@station, @before, &1),
            &Bodies.moon_az_el(@station, @before, &1),
            &Bodies.moon_illumination(@station, @before, &1),
            &Bodies.sun_elevation_deg_with_validity(@station, @before, &1),
            &Bodies.moon_elevation_deg_with_validity(@station, @before, &1),
            &Bodies.find_sun_elevation_crossings_with_validity(@station, from, until, &1),
            &Bodies.find_moon_elevation_crossings_with_validity(@station, from, until, &1),
            &Bodies.find_moon_transits_with_validity(@station, from, until, &1),
            &Observe.observe(@station, @before, :sun, &1),
            &Almanac.meridian_transits_with_validity(:analytic, :sun, @station, window, &1)
          ] do
        assert {:error, @side} = call.([])
        assert {:ok, %{degraded: :before_coverage}} = call.(validity: :permissive)
        assert {:error, {:invalid_option, :validity}} = call.(validity: :loose)
      end

      assert {:error, @side} = Bodies.sun_elevation_deg(@station, @before)
      assert {:error, @side} = Bodies.find_sun_elevation_crossings(@station, from, until)
      assert {:error, @side} = Almanac.meridian_transits(:sun, @station, window)
    end

    test "rise, culminate and set in that order" do
      from = ~U[2020-06-25 00:00:00Z]
      until = ~U[2020-06-26 00:00:00Z]

      {:ok, [%{kind: :rising} = rise, %{kind: :setting} = set]} =
        Bodies.find_sun_elevation_crossings(@station, from, until)

      {:ok, transits} = Almanac.meridian_transits(:sun, @station, {from, until})
      noon = Enum.find(transits, &(&1.kind == :upper))

      assert DateTime.before?(rise.time, noon.time) and DateTime.before?(noon.time, set.time)
      {:ok, elevation} = Bodies.sun_elevation_deg(@station, rise.time)
      assert_in_delta elevation, -0.833, 0.01
      {:ok, %{elevation_deg: look}} = Bodies.sun_az_el(@station, @time)
      {:ok, elevation} = Bodies.sun_elevation_deg(@station, @time)
      assert_in_delta elevation, look, 1.0e-12
    end

    test "have an apparent place that agrees with their observation" do
      {:ok, place} = Bodies.apparent_topocentric(:analytic, :sun, @station, @time)
      {:ok, look} = Bodies.sun_az_el(@station, @time)
      assert_in_delta place.altitude_deg, look.elevation_deg, 0.02
      assert_in_delta place.distance_km, look.range_km, 20_000
      assert place.degraded == nil

      {:ok, %{position_km: {x, y, z}}} = Bodies.apparent_geocentric(:analytic, 10, @time)
      assert_in_delta :math.atan2(y, x), place.right_ascension_deg * :math.pi() / 180, 1.0e-3

      # The Sun stays on the ecliptic, and the phase of the Moon is a difference of longitudes.
      {:ok, sun} = Almanac.ecliptic_position({x * 1000, y * 1000, z * 1000}, @time)
      assert_in_delta sun.latitude_deg, 0.0, 0.01
      {:ok, %{position_km: {x, y, z}}} = Bodies.apparent_geocentric(:analytic, :moon, @time)
      {:ok, moon} = Almanac.ecliptic_position({x * 1000, y * 1000, z * 1000}, @time)
      {:ok, phase} = Almanac.moon_phase_deg(@time)
      difference = moon.longitude_deg - sun.longitude_deg
      assert_in_delta difference - 360 * Float.floor(difference / 360), phase, 0.05

      {:ok, %{time_scales: scales}} = Time.time_scales_at(@time)
      {:ok, by_date} = Almanac.moon_phase_deg_jd(:tt, {scales.jd_whole, scales.tt_fraction})
      assert_in_delta phase, by_date, 1.0e-6

      assert {:error, :invalid_source} = Bodies.apparent_geocentric(nil, :sun, @time)
      assert {:error, {:invalid_body, :vulcan}} = Bodies.apparent_geocentric(:analytic, :vulcan, @time)
      assert {:error, reason} = Bodies.apparent_geocentric(:analytic, :mars, @time)
      assert is_binary(reason)
    end

    test "turn with the pole in the fixed frame" do
      epoch = [DateTime.to_unix(@time, :microsecond)]
      {:ok, %{sun: [without]}} = Sidereon.sun_moon_ecef(epoch)
      {:ok, %{sun: [with_pole]}} = Sidereon.sun_moon_ecef(epoch, polar_motion: @pole)
      refute without == with_pole
      # Two microradians at the distance of the Sun, in metres.
      assert_close(without, with_pole, 5.0e5)
      assert {:error, {:invalid_option, :polar_motion}} = Sidereon.sun_moon_ecef(epoch, polar_motion: :none)
    end
  end

  test "catalog parameters at an epoch have their rates applied" do
    {:ok, entry} = FrameCatalog.catalog_entry(:itrf2020, :itrf2014)
    {:ok, at_reference} = FrameCatalog.parameters_at(:itrf2020, :itrf2014, entry.reference_epoch_year)
    assert at_reference == entry.parameters
    {:ok, later} = FrameCatalog.parameters_at(:itrf2020, :itrf2014, entry.reference_epoch_year + 10)
    assert_in_delta later.scale_ppb, entry.parameters.scale_ppb + 10 * entry.rates.scale_ppb_per_year, 1.0e-12
    assert {:error, {:invalid_input, :epoch_year}} = FrameCatalog.parameters_at(:itrf2020, :itrf2014, nil)
    assert {:error, _} = FrameCatalog.parameters_at(:itrf2020, :nowhere, 2020.0)
  end

  describe "kernels" do
    setup do
      bytes = @spk |> Path.join("segment_types.bsp.gz") |> File.read!() |> :zlib.gunzip()
      big = @spk |> Path.join("segment_types_big.bsp.gz") |> File.read!() |> :zlib.gunzip()
      {:ok, kernel} = Ephemeris.load_bytes(bytes)
      %{bytes: bytes, big: big, kernel: kernel}
    end

    test "every segment evaluates to the state of the kernel", %{bytes: bytes, big: big, kernel: kernel} do
      {:ok, %{file_record: record, segments: segments}} = Ephemeris.read_directory(bytes)
      assert record == Ephemeris.file_record(kernel)
      assert record.byte_order == :little_endian
      assert record.internal_name == Ephemeris.internal_name(kernel)
      assert segments == Ephemeris.segments(kernel)
      {:ok, %{file_record: %{byte_order: :big_endian}, segments: big_segments}} = Ephemeris.read_directory(big)

      last = segments |> Enum.with_index() |> Map.new(fn {s, i} -> {{s.target, s.center}, i} end) |> Map.values()

      for index <- last do
        segment = Enum.at(segments, index)
        et = (segment.start_et + segment.stop_et) / 2
        {:ok, state} = Ephemeris.evaluate_segment(bytes, :little_endian, segment, et)
        assert Ephemeris.evaluate_segment(big, :big_endian, Enum.at(big_segments, index), et) == {:ok, state}
        {:ok, whole} = Ephemeris.state(kernel, segment.target, segment.center, et)
        assert {whole.position_km, whole.velocity_km_s} == {state.position_km, state.velocity_km_s}
      end

      segment = hd(segments)

      assert {:error, {:unsupported_segment_type, 77}} =
               Ephemeris.evaluate_segment(bytes, :little_endian, %{segment | data_type: 77}, segment.start_et)

      assert {:error, {:nif_error, _}} =
               Ephemeris.evaluate_segment(bytes, :little_endian, segment, segment.stop_et + 1.0e9)

      evaluate = &Ephemeris.evaluate_segment(bytes, :little_endian, &1, segment.start_et)

      for key <- Map.keys(segment) do
        assert evaluate.(Map.delete(segment, key)) == {:error, {:missing_field, key}}
        assert evaluate.(Map.put(segment, key, :none)) == {:error, {:invalid_field, key}}
      end

      assert {:error, {:parse_error, _}} = Ephemeris.read_directory("no kernel")
    end

    test "answer in a stated inertial frame", %{kernel: kernel} do
      segment = Enum.find(Ephemeris.segments(kernel), &(&1.frame == 1))
      et = (segment.start_et + segment.stop_et) / 2
      {:ok, j2000} = Ephemeris.state(kernel, segment.target, segment.center, et)
      {:ok, ecliptic} = Ephemeris.state(kernel, segment.target, segment.center, et, frame: 17)
      {:ok, rotation} = Ephemeris.inertial_frame_rotation(1, 17)
      size = j2000.position_km |> Tuple.to_list() |> Enum.map(&abs/1) |> Enum.max()

      assert ecliptic.frame == 17
      assert_close(ecliptic.position_km, apply_matrix(rotation, j2000.position_km), size * 1.0e-12)
      {:ok, back} = Ephemeris.inertial_frame_rotation(17, 1)
      for {a, b} <- Enum.zip(back, transposed(rotation)), do: assert_close(a, b, 1.0e-15)

      assert "J2000" = Ephemeris.inertial_frame_name(1)
      assert "ECLIPJ2000" = Ephemeris.inertial_frame_name(17)
      assert Ephemeris.inertial_frame_name(3000) == nil
      assert {:error, {:non_inertial_frame_rotation, 1, 3000}} = Ephemeris.inertial_frame_rotation(1, 3000)
      assert {:error, {:missing_field, :frame}} = Ephemeris.state(kernel, segment.target, segment.center, et, [])
    end

    test "are searched from the last loaded one", %{kernel: kernel} do
      {:ok, eros} = Ephemeris.load(Path.join(@spk, "horizons_eros_type21.bsp"))
      {:ok, set} = Ephemeris.Kernels.new([kernel, eros])
      assert set.count == 2

      for source <- [kernel, eros], segment <- Enum.take(Ephemeris.segments(source), 1) do
        et = (segment.start_et + segment.stop_et) / 2
        expected = Ephemeris.state(source, segment.target, segment.center, et)
        assert {:ok, _} = expected
        assert Ephemeris.Kernels.state(set, segment.target, segment.center, et) == expected
        {:ok, %{frame: 17}} = Ephemeris.Kernels.state(set, segment.target, segment.center, et, frame: 17)
      end

      assert {:error, {:unknown_body, 12_345}} = Ephemeris.Kernels.state(set, 12_345, 0, 0.0)
      assert {:error, :no_kernels} = Ephemeris.Kernels.new([])
      assert {:error, {:invalid_kernel, 1}} = Ephemeris.Kernels.new([kernel, nil])
    end
  end
end

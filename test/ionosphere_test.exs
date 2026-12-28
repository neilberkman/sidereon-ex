defmodule Sidereon.GNSS.IonosphereTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Ionosphere
  alias Sidereon.GNSS.Time.Instant
  alias Sidereon.Test.CoreGolden

  # Synthetic 7x7 two-map IONEX grid (committed fixture): latitudes 60..-60 step
  # -20, longitudes -180..180 step 60, two epochs at 2020-06-24 00:00 and 02:00.
  # Same bytes the parity generator uses, so the slant delay below can be checked
  # against the IONEX reference fixture.
  @ionex_path Path.join(__DIR__, "fixtures/synthetic_2map_7x7.20i")
  @ionex File.read!(@ionex_path)

  # GPS broadcast coefficients used across the Klobuchar reference fixtures.
  @klobuchar_params %{
    alpha: {0.1490116119384766e-7, 0.2235174179077148e-7, -0.1192092895507813e-6, -0.1192092895507813e-6},
    beta: {96_256.0, 131_072.0, -65_536.0, -589_824.0}
  }

  # Galileo broadcast effective-ionisation coefficients (high-activity reference
  # set) and a single reference ray from the NeQuick-G benchmark suite, with the
  # reference slant TEC the full 3D integration reproduces.
  @nequick_coeffs %{ai0: 236.831641, ai1: -0.39362878, ai2: 0.00402826613}
  @nequick_ray %{
    month: 4,
    utc_hours: 0.0,
    station_lon_deg: 297.66,
    station_lat_deg: 82.49,
    station_height_m: 78.11,
    satellite_lon_deg: 8.23,
    satellite_lat_deg: 54.29,
    satellite_height_m: 20_281_546.18
  }
  @nequick_reference_stec 20.40224
  @galileo_e1_hz 1_575_420_000.0

  describe "nequick_g_stec/2 (full 3D slant integration)" do
    test "reproduces the reference benchmark slant TEC" do
      assert {:ok, stec} = Ionosphere.nequick_g_stec(@nequick_coeffs, @nequick_ray)
      assert stec === CoreGolden.f(CoreGolden.load("benchmarks.json")["nequick_tecu"])
      assert_in_delta stec, @nequick_reference_stec, 1.0e-4
    end

    test "rejects an out-of-range month" do
      assert {:error, _reason} =
               Ionosphere.nequick_g_stec(@nequick_coeffs, %{@nequick_ray | month: 13})
    end

    test "rejects a malformed ray" do
      assert {:error, :bad_nequick_ray} =
               Ionosphere.nequick_g_stec(@nequick_coeffs, %{month: 4})
    end
  end

  describe "nequick_g_delay/3 (full 3D slant delay)" do
    test "maps the slant TEC with the dispersive factor" do
      assert {:ok, delay} = Ionosphere.nequick_g_delay(@nequick_coeffs, @nequick_ray, @galileo_e1_hz)
      assert delay === CoreGolden.f(CoreGolden.load("benchmarks.json")["nequick_e1_m"])
      assert delay > 0.0
    end
  end

  describe "klobuchar_delay/7" do
    test "returns a positive L1 group delay in meters" do
      assert {:ok, delay_m} =
               Ionosphere.klobuchar_delay(
                 @klobuchar_params,
                 40.0,
                 -100.0,
                 30.0,
                 85.0,
                 {{2020, 6, 24}, {14, 0, 0}},
                 1_575_420_000.0
               )

      assert is_float(delay_m)
      assert delay_m > 0.0
    end

    test "an L2 carrier delay exceeds the L1 delay (dispersive 1/f^2 scaling)" do
      epoch = {{2020, 6, 24}, {14, 0, 0}}

      {:ok, l1} =
        Ionosphere.klobuchar_delay(
          @klobuchar_params,
          40.0,
          -100.0,
          30.0,
          85.0,
          epoch,
          1_575_420_000.0
        )

      {:ok, l2} =
        Ionosphere.klobuchar_delay(
          @klobuchar_params,
          40.0,
          -100.0,
          30.0,
          85.0,
          epoch,
          1_227_600_000.0
        )

      assert l2 > l1
    end

    test "rejects malformed coefficient parameters" do
      assert {:error, :bad_klobuchar_params} =
               Ionosphere.klobuchar_delay(
                 %{},
                 40.0,
                 -100.0,
                 30.0,
                 85.0,
                 {{2020, 6, 24}, {0, 0, 0}},
                 1_575_420_000.0
               )

      assert {:error, :bad_coefficients} =
               Ionosphere.klobuchar_delay(
                 %{alpha: {1, 2, 3}, beta: {1, 2, 3, 4}},
                 40.0,
                 -100.0,
                 30.0,
                 85.0,
                 {{2020, 6, 24}, {0, 0, 0}},
                 1_575_420_000.0
               )
    end

    test "returns the RTKLIB Klobuchar L1 delay at mid-latitudes" do
      params = %{
        alpha: {1.024454832077e-08, 2.235174179077e-08, -5.960464477539e-08, -1.192092895508e-07},
        beta: {96_256.0, 131_072.0, -65_536.0, -589_824.0}
      }

      {:ok, delay_m} =
        Ionosphere.klobuchar_delay(
          params,
          40.0,
          -100.0,
          30.0,
          85.0,
          {{2020, 6, 24}, {14, 0, 0}},
          1_575_420_000.0
        )

      assert delay_m === CoreGolden.f(CoreGolden.load("defaults.json")["ionosphere"]["klobuchar_m"])
    end
  end

  describe "galileo_nequick_g_delay/8" do
    # Galileo broadcast effective-ionisation coefficients (ai0/ai1/ai2).
    @nequick_coeffs %{ai0: 65.0, ai1: 0.25, ai2: -0.02}

    test "returns a positive E1 group delay in meters" do
      assert {:ok, delay_m} =
               Ionosphere.galileo_nequick_g_delay(
                 @nequick_coeffs,
                 47.0,
                 8.0,
                 122.0,
                 37.0,
                 {{2021, 3, 21}, {0, 0, 0}},
                 1_575_420_000.0,
                 time_scale: :gst
               )

      assert is_float(delay_m)
      assert delay_m > 0.0
    end

    test "matches the core NeQuick-G kernel bit-for-bit (0 ULP) across three epochs" do
      # Goldens produced directly by sidereon-core
      # `atmosphere::ionosphere::ionosphere_delay` with the `GalileoNequickG`
      # model over the same split-Julian-date instant the public path forms, so
      # the public wrapper agrees to the full f64 (== compares all bits).
      assert {:ok, 0.2275379061294803} =
               Ionosphere.galileo_nequick_g_delay(
                 %{ai0: 65.0, ai1: 0.25, ai2: -0.02},
                 47.0,
                 8.0,
                 122.0,
                 37.0,
                 {{2021, 3, 21}, {0, 0, 0}},
                 1_575_420_000.0,
                 time_scale: :gst
               )

      assert {:ok, 12.9844374686208432} =
               Ionosphere.galileo_nequick_g_delay(
                 %{ai0: 120.0, ai1: -1.5, ai2: 0.3},
                 -12.5,
                 130.0,
                 300.0,
                 20.0,
                 {{2021, 7, 2}, {12, 0, 0}},
                 1_575_420_000.0,
                 time_scale: :gst
               )

      assert {:ok, 0.870160732798960779} =
               Ionosphere.galileo_nequick_g_delay(
                 %{ai0: 40.0, ai1: 0.0, ai2: 0.0},
                 0.0,
                 0.0,
                 0.0,
                 90.0,
                 {{2021, 9, 22}, {6, 0, 0}},
                 1_575_420_000.0,
                 time_scale: :gst
               )
    end

    test "an E5a carrier delay exceeds the E1 delay (dispersive 1/f^2 scaling)" do
      epoch = {{2021, 3, 21}, {0, 0, 0}}

      {:ok, e1} =
        Ionosphere.galileo_nequick_g_delay(
          @nequick_coeffs,
          47.0,
          8.0,
          122.0,
          37.0,
          epoch,
          1_575_420_000.0,
          time_scale: :gst
        )

      {:ok, e5a} =
        Ionosphere.galileo_nequick_g_delay(
          @nequick_coeffs,
          47.0,
          8.0,
          122.0,
          37.0,
          epoch,
          1_176_450_000.0,
          time_scale: :gst
        )

      assert e5a > e1
    end

    test "azimuth does not change the NeQuick-G delay (slant by elevation only)" do
      epoch = {{2021, 3, 21}, {0, 0, 0}}

      {:ok, a} =
        Ionosphere.galileo_nequick_g_delay(
          @nequick_coeffs,
          47.0,
          8.0,
          0.0,
          37.0,
          epoch,
          1_575_420_000.0,
          time_scale: :gst
        )

      {:ok, b} =
        Ionosphere.galileo_nequick_g_delay(
          @nequick_coeffs,
          47.0,
          8.0,
          270.0,
          37.0,
          epoch,
          1_575_420_000.0,
          time_scale: :gst
        )

      assert a == b
    end

    test "rejects malformed coefficient parameters" do
      assert {:error, :bad_nequick_params} =
               Ionosphere.galileo_nequick_g_delay(
                 %{},
                 47.0,
                 8.0,
                 122.0,
                 37.0,
                 {{2021, 3, 21}, {0, 0, 0}},
                 1_575_420_000.0,
                 time_scale: :gst
               )
    end

    test "the time scale of the civil time is required" do
      epoch = {{2021, 3, 21}, {12, 0, 0}}
      delay = &Ionosphere.galileo_nequick_g_delay(@nequick_coeffs, 47.0, 8.0, 122.0, 37.0, epoch, 1_575_420_000.0, &1)

      assert delay.([]) == {:error, {:missing_field, :time_scale}}
      assert delay.(time_scale: nil) == {:error, {:missing_field, :time_scale}}
      assert delay.(time_scale: :local) == {:error, {:unknown_time_scale, :local}}
      assert delay.(scale: :gst) == {:error, {:invalid_option, :scale}}
      assert {:ok, gst} = delay.(time_scale: :gst)
      assert delay.(time_scale: "GST") == {:ok, gst}
      assert {:ok, _} = delay.(time_scale: :utc)
    end
  end

  describe "model arguments the boundary cannot carry" do
    @oversized Integer.pow(10, 400)
    @epoch {{2021, 3, 21}, {0, 0, 0}}

    test "Klobuchar names each argument and coefficient by field" do
      klobuchar = fn params, lat, epoch, frequency ->
        Ionosphere.klobuchar_delay(params, lat, -100.0, 30.0, 85.0, epoch, frequency)
      end

      assert klobuchar.(@klobuchar_params, :north, @epoch, 1.0e9) == {:error, {:invalid_double, :lat_deg, :north}}

      assert klobuchar.(@klobuchar_params, 40.0, @epoch, @oversized) ==
               {:error, {:value_out_of_range, :frequency_hz, @oversized}}

      bad_alpha = %{@klobuchar_params | alpha: {1.0e-8, "0", 0.0, 0.0}}
      assert klobuchar.(bad_alpha, 40.0, @epoch, 1.0e9) == {:error, {:invalid_double, :alpha, "0"}}

      assert klobuchar.(@klobuchar_params, 40.0, {{2021, 3, 21}, {12.0, 0, 0}}, 1.0e9) ==
               {:error, {:invalid_epoch_field, :hour, 12.0}}

      assert klobuchar.(@klobuchar_params, 40.0, {{2021, 3, 21}, {0, 0, @oversized}}, 1.0e9) ==
               {:error, {:value_out_of_range, :second, @oversized}}

      # An integer argument that a double holds is read as that double.
      assert {:ok, integer_lat} = klobuchar.(@klobuchar_params, 40, @epoch, 1_575_420_000)
      assert {:ok, ^integer_lat} = klobuchar.(@klobuchar_params, 40.0, @epoch, 1_575_420_000.0)
    end

    test "compact NeQuick-G names each argument, coefficient and epoch field" do
      nequick = fn coeffs, lat, epoch ->
        Ionosphere.galileo_nequick_g_delay(coeffs, lat, 8.0, 122.0, 37.0, epoch, 1_575_420_000.0, time_scale: :gst)
      end

      coeffs = %{ai0: 65.0, ai1: 0.25, ai2: -0.02}

      assert nequick.(%{coeffs | ai1: nil}, 47.0, @epoch) == {:error, {:invalid_double, :ai1, nil}}
      assert nequick.(coeffs, @oversized, @epoch) == {:error, {:value_out_of_range, :lat_deg, @oversized}}

      assert nequick.(coeffs, 47.0, {{2_147_483_648, 3, 21}, {0, 0, 0}}) ==
               {:error, {:value_out_of_range, :year, 2_147_483_648}}

      assert nequick.(coeffs, 47.0, :equinox) == {:error, :bad_epoch}
    end

    test "full NeQuick-G names each ray field and the carrier" do
      assert Ionosphere.nequick_g_stec(@nequick_coeffs, %{@nequick_ray | month: 4.0}) ==
               {:error, {:invalid_integer, :month, 4.0}}

      assert Ionosphere.nequick_g_stec(@nequick_coeffs, %{@nequick_ray | month: 256}) ==
               {:error, {:value_out_of_range, :month, 256}}

      assert Ionosphere.nequick_g_stec(@nequick_coeffs, %{@nequick_ray | station_height_m: "78"}) ==
               {:error, {:invalid_double, :station_height_m, "78"}}

      assert Ionosphere.nequick_g_delay(@nequick_coeffs, @nequick_ray, :e1) ==
               {:error, {:invalid_double, :frequency_hz, :e1}}
    end
  end

  describe "parse_ionex/1 and ionex_slant_delay/7" do
    setup do
      {:ok, handle} = Ionosphere.parse_ionex(@ionex)
      {:ok, handle: handle}
    end

    test "parse_ionex/1 returns a resource handle" do
      assert {:ok, handle} = Ionosphere.parse_ionex(@ionex)
      assert is_reference(handle)
    end

    test "parse_ionex/1 errors on a malformed buffer" do
      assert {:error, _reason} = Ionosphere.parse_ionex("not an ionex file\n")
    end

    test "ionex_to_string/1 round-trips to a re-parseable product", %{handle: handle} do
      assert {:ok, text} = Ionosphere.ionex_to_string(handle)
      assert is_binary(text)
      assert {:ok, reparsed} = Ionosphere.parse_ionex(text)
      assert is_reference(reparsed)

      epoch = {{2020, 6, 24}, {1, 0, 0}}

      {:ok, original} =
        Ionosphere.ionex_slant_delay(handle, 45.0, 10.0, 60.0, 60.0, epoch, 1_575_420_000.0)

      {:ok, after_round_trip} =
        Ionosphere.ionex_slant_delay(reparsed, 45.0, 10.0, 60.0, 60.0, epoch, 1_575_420_000.0)

      assert after_round_trip == original
    end

    test "slant delay matches the reference fixture L1 value bit-for-bit (0 ULP)", %{
      handle: handle
    } do
      # Same inputs as the IONEX reference fixture 'interior_l1': lat 45, lon 10,
      # az 60, el 60, L1, epoch 2020-06-24 01:00:00.
      assert {:ok, delay_m} =
               Ionosphere.ionex_slant_delay(
                 handle,
                 45.0,
                 10.0,
                 60.0,
                 60.0,
                 {{2020, 6, 24}, {1, 0, 0}},
                 1_575_420_000.0
               )

      assert delay_m === CoreGolden.f(CoreGolden.load("defaults.json")["ionosphere"]["ionex_m"])
    end

    test "an L2 slant delay exceeds the L1 slant delay", %{handle: handle} do
      epoch = {{2020, 6, 24}, {1, 0, 0}}

      {:ok, l1} =
        Ionosphere.ionex_slant_delay(handle, 45.0, 10.0, 60.0, 60.0, epoch, 1_575_420_000.0)

      {:ok, l2} =
        Ionosphere.ionex_slant_delay(handle, 45.0, 10.0, 60.0, 60.0, epoch, 1_227_600_000.0)

      assert l2 > l1
    end

    test "rejects a non-integer-second epoch (IONEX axis is integer seconds)", %{handle: handle} do
      assert {:error, :non_integer_second_epoch} =
               Ionosphere.ionex_slant_delay(
                 handle,
                 45.0,
                 10.0,
                 60.0,
                 60.0,
                 ~N[2020-06-24 01:00:00.500],
                 1_575_420_000.0
               )
    end
  end

  describe "broadcast_delay/5" do
    @receiver {40.0, -100.0, 250.0}
    @direction {30.0, 85.0}
    @l1 1_575_420_000.0

    test "reads the instant in the time of the model, whatever its own scale is" do
      # 14:00:00 in GPS time was 13:59:42 in UTC.
      models = [
        {{:klobuchar, @klobuchar_params},
         &Ionosphere.klobuchar_delay(@klobuchar_params, 40.0, -100.0, 30.0, 85.0, &1, @l1)},
        {{:galileo_nequick_g, %{ai0: 120.0, ai1: 0.1, ai2: 0.01}},
         &Ionosphere.galileo_nequick_g_delay(
           %{ai0: 120.0, ai1: 0.1, ai2: 0.01},
           40.0,
           -100.0,
           30.0,
           85.0,
           &1,
           @l1,
           time_scale: :gst
         )}
      ]

      for {model, civil_delay} <- models do
        delay = &Ionosphere.broadcast_delay(model, @receiver, @direction, &1, @l1)
        {:ok, expected} = civil_delay.({{2020, 6, 24}, {14, 0, 0}})
        assert {:ok, utc} = delay.(~U[2020-06-24 13:59:42Z])
        assert_in_delta utc, expected, 1.0e-9
        {:ok, instant} = Instant.from_calendar(:gpst, {{2020, 6, 24}, {14, 0, 0}})
        assert {:ok, gpst} = delay.(instant)
        assert_in_delta gpst, expected, 1.0e-9
        assert {:ok, later} = delay.(~U[2020-06-24 14:00:00Z])
        refute_in_delta later, expected, 1.0e-9
        assert delay.(:now) == {:error, {:invalid_input, :instant}}
      end
    end

    test "names what it cannot take" do
      at = ~U[2020-06-24 14:00:00Z]

      assert Ionosphere.broadcast_delay({:other, %{}}, @receiver, @direction, at, @l1) ==
               {:error, {:invalid_input, :model}}

      assert Ionosphere.broadcast_delay({:klobuchar, %{}}, @receiver, @direction, at, @l1) ==
               {:error, :bad_klobuchar_params}

      assert {:error, {:invalid_double, :height_m, nil}} =
               Ionosphere.broadcast_delay({:klobuchar, @klobuchar_params}, {40.0, 0.0, nil}, @direction, at, @l1)

      assert {:error, _reason} =
               Ionosphere.broadcast_delay({:klobuchar, @klobuchar_params}, {95.0, 0.0, 0.0}, @direction, at, @l1)
    end

    test "the ionisation level follows the dip latitude" do
      level = &Ionosphere.galileo_effective_ionisation_level(%{ai0: 100.0, ai1: 0.5, ai2: 0.01}, &1)
      assert level.(0) == {:ok, 100.0}
      assert level.(10.0) == {:ok, 106.0}
      zeros = %{ai0: 0.0, ai1: 0.0, ai2: 0.0}
      assert Ionosphere.galileo_effective_ionisation_level(zeros, 30.0) == {:ok, 63.7}
      assert {:error, {:invalid_double, :modified_dip_latitude_deg, nil}} = level.(nil)
    end
  end
end

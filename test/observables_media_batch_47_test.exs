defmodule Sidereon.ObservablesMediaBatch47Test do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.{Broadcast, Ionosphere, Observables, PreciseEphemeris, SP3}
  alias Sidereon.GNSS.Ionosphere.SlantPolicy
  alias Sidereon.GNSS.PreciseEphemeris.{Interpolant, InterpolantArtifact}
  alias Sidereon.Test.CoreGolden

  @fixtures Path.expand("fixtures", __DIR__)

  setup_all do
    golden = CoreGolden.load("batch_media_terrain_47.json")
    sp3 = SP3.load!(Path.join(@fixtures, "sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"))
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    {:ok, ionex} = Ionosphere.parse_ionex(File.read!(Path.join(@fixtures, "synthetic_2map_7x7.20i")))
    {:ok, interp} = Interpolant.from_sp3(sp3)
    {:ok, artifact_bytes} = InterpolantArtifact.artifact_bytes(sp3)
    {:ok, artifact} = InterpolantArtifact.open(artifact_bytes)
    samples = SP3.precise_ephemeris_samples(sp3)
    {:ok, precise} = PreciseEphemeris.from_samples(samples)

    rx = CoreGolden.tuple3(golden["rx"])

    %{
      golden: golden,
      sp3: sp3,
      nav: nav,
      ionex: ionex,
      interp: interp,
      artifact: artifact,
      precise: precise,
      rx: rx
    }
  end

  defp assert_media_bits(actual, expected_json, epoch) do
    assert CoreGolden.bits(actual.range_m) == CoreGolden.bits(expected_json["range_m"])
    assert CoreGolden.bits(actual.media.troposphere_m) == CoreGolden.bits(expected_json["troposphere_m"])
    assert CoreGolden.bits(actual.media.ionosphere_m) == CoreGolden.bits(expected_json["ionosphere_m"])
    assert CoreGolden.bits(actual.media.total_m) == CoreGolden.bits(expected_json["total_m"])

    p = actual.prediction
    assert CoreGolden.bits(p.geometric_range_m) == CoreGolden.bits(expected_json["geometric_range_m"])
    assert CoreGolden.bits(p.range_rate_m_s) == CoreGolden.bits(expected_json["range_rate_m_s"])
    assert CoreGolden.bits(p.doppler_hz) == CoreGolden.bits(expected_json["doppler_hz"])
    assert CoreGolden.bits(p.elevation_deg) == CoreGolden.bits(expected_json["elevation_deg"])
    assert CoreGolden.bits(p.azimuth_deg) == CoreGolden.bits(expected_json["azimuth_deg"])
    assert NaiveDateTime.diff(epoch, p.transmit_time, :microsecond) == expected_json["transmit_offset_us"]
    assert_vec3_bits(p.los_unit, CoreGolden.tuple3(expected_json["los_unit"]))
    assert_vec3_bits(p.sat_pos_ecef_m, CoreGolden.tuple3(expected_json["sat_pos_ecef_m"]))
    assert_vec3_bits(p.sat_velocity_m_s, CoreGolden.tuple3(expected_json["sat_velocity_m_s"]))

    if expected_json["sat_clock_s"] != nil do
      assert CoreGolden.bits(p.sat_clock_s) == CoreGolden.bits(expected_json["sat_clock_s"])
    end
  end

  defp assert_vec3_bits({ax, ay, az}, {bx, by, bz}) do
    assert CoreGolden.bits(ax) == CoreGolden.bits(bx)
    assert CoreGolden.bits(ay) == CoreGolden.bits(by)
    assert CoreGolden.bits(az) == CoreGolden.bits(bz)
  end

  test "predict_batch matches scalar predict bit-for-bit across SP3, Broadcast, PreciseEphemeris, and Interpolant",
       ctx do
    sp3_epoch = ~N[2020-06-24 01:00:00]
    nav_epoch = ~N[2020-06-25 02:00:00]
    sp3_reqs = Enum.map(ctx.golden["sp3_sats"], fn sat -> {sat, ctx.rx, sp3_epoch} end)
    nav_reqs = Enum.map(ctx.golden["nav_sats"], fn sat -> {sat, ctx.rx, nav_epoch} end)

    # SP3 serial == parallel == scalar
    sp3_serial = Observables.predict_batch(ctx.sp3, sp3_reqs)
    sp3_parallel = Observables.predict_batch(ctx.sp3, sp3_reqs, parallel: true)
    sp3_scalar = Enum.map(sp3_reqs, fn {sat, rx, ep} -> Observables.predict(ctx.sp3, sat, rx, ep) end)
    assert sp3_serial == sp3_parallel
    assert sp3_serial == sp3_scalar

    # SP3 predict_batch & predict_batch_detailed accept UTC and non-UTC DateTime on parallel: false and true
    dt_utc = ~U[2020-06-24 01:00:00Z]
    dt_plus2 = %{DateTime.add(dt_utc, 7200, :second) | utc_offset: 7200, time_zone: "Etc/GMT-2"}
    dt_reqs_utc = Enum.map(ctx.golden["sp3_sats"], fn sat -> {sat, ctx.rx, dt_utc} end)
    dt_reqs_off = Enum.map(ctx.golden["sp3_sats"], fn sat -> {sat, ctx.rx, dt_plus2} end)

    assert Observables.predict_batch(ctx.sp3, dt_reqs_utc, parallel: false) == sp3_serial
    assert Observables.predict_batch(ctx.sp3, dt_reqs_utc, parallel: true) == sp3_serial
    assert Observables.predict_batch(ctx.sp3, dt_reqs_off, parallel: false) == sp3_serial
    assert Observables.predict_batch(ctx.sp3, dt_reqs_off, parallel: true) == sp3_serial
    assert Observables.predict_batch_detailed(ctx.sp3, dt_reqs_utc, parallel: false) == sp3_serial
    assert Observables.predict_batch_detailed(ctx.sp3, dt_reqs_off, parallel: false) == sp3_serial

    # SP3 predict_batch & predict_batch_detailed isolate overflowing receiver coords per row
    first_sat = hd(ctx.golden["sp3_sats"])
    huge_int = Integer.pow(10, 400)
    mixed_reqs = [{first_sat, ctx.rx, sp3_epoch}, {first_sat, {huge_int, 0.0, 0.0}, sp3_epoch}]
    [{:ok, ok_s}, {:error, :invalid_receiver}] = Observables.predict_batch(ctx.sp3, mixed_reqs, parallel: false)
    [{:ok, ok_p}, {:error, :invalid_receiver}] = Observables.predict_batch(ctx.sp3, mixed_reqs, parallel: true)
    assert ok_s == ok_p

    [{:ok, det_s}, {:error, %{family: "ElixirInputError", reason: :invalid_receiver}}] =
      Observables.predict_batch_detailed(ctx.sp3, mixed_reqs, parallel: false)

    [{:ok, det_p}, {:error, %{family: "ElixirInputError", reason: :invalid_receiver}}] =
      Observables.predict_batch_detailed(ctx.sp3, mixed_reqs, parallel: true)

    assert det_s == det_p

    # predict_batch_with_media validates call-level options even on empty or all-invalid batches,
    # surfaces typed errors on non-IONEX refs, and returns structured error maps in detailed form
    bad_ref = make_ref()

    assert {:error, :invalid_input} =
             Observables.predict_batch_with_media(ctx.sp3, [],
               troposphere: [pressure_hpa: -10.0, temperature_k: 288.15, relative_humidity: 0.5]
             )

    assert {:error, :invalid_input} =
             Observables.predict_batch_with_media(ctx.sp3, [{"BAD", {0, 0, 0}, :bad}],
               troposphere: [pressure_hpa: -10.0, temperature_k: 288.15, relative_humidity: 0.5]
             )

    assert {:error, {:invalid_option, :ionosphere}} =
             Observables.predict_batch_with_media(ctx.sp3, [], carrier_hz: 1_575.42e6, ionosphere: {:ionex, bad_ref})

    assert {:error, {:invalid_option, :ionosphere}} =
             Observables.predict_with_media(ctx.sp3, first_sat, ctx.rx, sp3_epoch,
               carrier_hz: 1_575.42e6,
               ionosphere: {:ionex, bad_ref}
             )

    assert {:error, {:invalid_option, :ionosphere}} =
             Observables.predict_with_media(ctx.sp3, first_sat, ctx.rx, sp3_epoch,
               carrier_hz: 1_575.42e6,
               ionosphere: {:ionex_with_policy, bad_ref, []}
             )

    assert {:error, %{family: "ElixirInputError", kind: _, reason: :invalid_input}} =
             Observables.predict_batch_with_media_detailed(ctx.sp3, [{first_sat, ctx.rx, sp3_epoch}],
               troposphere: [pressure_hpa: -10.0, temperature_k: 288.15, relative_humidity: 0.5]
             )

    assert {:error, %{family: "ElixirInputError", kind: _, reason: {:invalid_option, :ionosphere}}} =
             Observables.predict_batch_with_media_detailed(ctx.sp3, [],
               carrier_hz: 1_575.42e6,
               ionosphere: {:ionex, bad_ref}
             )

    # Broadcast serial == parallel == scalar
    nav_serial = Observables.predict_batch(ctx.nav, nav_reqs)
    nav_parallel = Observables.predict_batch(ctx.nav, nav_reqs, parallel: true)
    nav_scalar = Enum.map(nav_reqs, fn {sat, rx, ep} -> Observables.predict(ctx.nav, sat, rx, ep) end)
    assert nav_serial == nav_parallel
    assert nav_serial == nav_scalar

    # PreciseEphemeris & Interpolant serial == parallel
    prec_s = Observables.predict_batch(ctx.precise, sp3_reqs)
    prec_p = Observables.predict_batch(ctx.precise, sp3_reqs, parallel: true)
    assert prec_s == prec_p
    assert Enum.all?(prec_s, &match?({:ok, _}, &1))

    int_s = Observables.predict_batch(ctx.interp, sp3_reqs)
    int_p = Observables.predict_batch(ctx.interp, sp3_reqs, parallel: true)
    assert int_s == int_p
    assert int_s == sp3_serial

    art_s = Observables.predict_batch(ctx.artifact, sp3_reqs)
    art_p = Observables.predict_batch(ctx.artifact, sp3_reqs, parallel: true)
    assert art_s == art_p
    assert art_s == sp3_serial
  end

  test "predict_with_media and predict_batch_with_media match core bits across media models", ctx do
    sp3_epoch = ~N[2020-06-24 01:00:00]
    nav_epoch = ~N[2020-06-25 02:00:00]
    sp3_reqs = Enum.map(ctx.golden["sp3_sats"], fn sat -> {sat, ctx.rx, sp3_epoch} end)
    nav_reqs = Enum.map(ctx.golden["nav_sats"], fn sat -> {sat, ctx.rx, nav_epoch} end)
    first_sat = hd(ctx.golden["sp3_sats"])

    met = [pressure_hpa: 1013.25, temperature_k: 288.15, relative_humidity: 0.6]

    klob =
      {:klobuchar, {1.0e-8, 1.5e-8, -5.9e-8, -5.9e-8}, {9.0e4, 1.3e5, -1.9e5, -1.9e5}}

    neq = {:galileo_nequick_g, 120.0, 0.4, 0.01}

    # 1. Niell + Klobuchar on SP3 (scalar == batch serial == batch parallel == golden)
    klob_opts = [carrier_hz: 1_575.42e6, troposphere: met, ionosphere: klob]
    {:ok, batch_s} = Observables.predict_batch_with_media(ctx.sp3, sp3_reqs, klob_opts)
    {:ok, batch_p} = Observables.predict_batch_with_media(ctx.sp3, sp3_reqs, Keyword.put(klob_opts, :parallel, true))
    assert batch_s == batch_p

    Enum.zip([sp3_reqs, batch_s, ctx.golden["sp3_media_klob"]])
    |> Enum.each(fn {{sat, rx, ep}, {:ok, row}, expected_json} ->
      {:ok, scalar} = Observables.predict_with_media(ctx.sp3, sat, rx, ep, klob_opts)
      assert scalar == row
      assert_media_bits(row, expected_json, ep)
    end)

    # Non-UTC DateTime offset gives identical bits to UTC NaiveDateTime
    shifted_dt = %{
      DateTime.add(~U[2020-06-24 01:00:00Z], 7200, :second)
      | utc_offset: 7200,
        time_zone: "Etc/GMT-2"
    }

    {:ok, from_offset} = Observables.predict_with_media(ctx.sp3, first_sat, ctx.rx, shifted_dt, klob_opts)
    assert {:ok, from_offset} == hd(batch_s)

    # 2. VMF1 + Galileo NeQuick-G on SP3
    vmf1_opts = [
      carrier_hz: 1_575.42e6,
      troposphere: Keyword.put(met, :mapping, {:vmf1, 0.00123, 0.00056}),
      ionosphere: neq
    ]

    {:ok, batch_vmf1} = Observables.predict_batch_with_media(ctx.sp3, sp3_reqs, vmf1_opts)

    Enum.zip(batch_vmf1, ctx.golden["sp3_media_vmf1"])
    |> Enum.each(fn {{:ok, row}, expected_json} -> assert_media_bits(row, expected_json, sp3_epoch) end)

    # 3. Niell + IONEX with hold policy on SP3
    ionex_opts = [
      carrier_hz: 1_575.42e6,
      troposphere: met,
      ionosphere: {:ionex_with_policy, ctx.ionex, SlantPolicy.hold()}
    ]

    {:ok, batch_ionex} = Observables.predict_batch_with_media(ctx.sp3, sp3_reqs, ionex_opts)

    Enum.zip(batch_ionex, ctx.golden["sp3_media_ionex"])
    |> Enum.each(fn {{:ok, row}, expected_json} -> assert_media_bits(row, expected_json, sp3_epoch) end)

    # 4. Niell + Klobuchar on Broadcast
    {:ok, nav_batch} = Observables.predict_batch_with_media(ctx.nav, nav_reqs, klob_opts)

    Enum.zip(nav_batch, ctx.golden["nav_media_klob"])
    |> Enum.each(fn {{:ok, row}, expected_json} -> assert_media_bits(row, expected_json, nav_epoch) end)

    # 5. Disabled media reproduces geometric_range_m with zero media delays
    {:ok, no_media} = Observables.predict_with_media(ctx.sp3, first_sat, ctx.rx, sp3_epoch)
    assert CoreGolden.bits(no_media.range_m) == CoreGolden.bits(no_media.prediction.geometric_range_m)
    assert no_media.media == %{troposphere_m: 0.0, ionosphere_m: 0.0, total_m: 0.0}

    # 6. Detailed sibling preserves structured per-row errors alongside valid rows
    mixed = [{first_sat, ctx.rx, sp3_epoch}, {"G99", ctx.rx, sp3_epoch}, {:bad_row}]
    {:ok, [ok_row, err_sat, err_shape]} = Observables.predict_batch_with_media_detailed(ctx.sp3, mixed, klob_opts)
    assert {:ok, _} = ok_row
    assert {:error, %{family: "ObservablesError"}} = err_sat
    assert {:error, %{family: "ElixirInputError"}} = err_shape
  end
end

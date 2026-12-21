defmodule Sidereon.TimeFormats47Test do
  use ExUnit.Case, async: true

  import Bitwise

  alias Sidereon.EOP
  alias Sidereon.EOP.TimeScales
  alias Sidereon.GNSS.Time
  alias Sidereon.GNSS.Time.{Ccsds, GpsCoord, Iso8601, TimeModelError}
  alias Sidereon.GNSS.Time.Ccsds.{CdsPField, CdsTime, CucPField, CucTime}
  alias Sidereon.GNSS.Time.GpsCoord.{Days, ModifiedJulianDateSplit, Seconds}
  alias Sidereon.GNSS.Time.Iso8601.{FormatOptions, Iso8601DateTime}
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
  alias Sidereon.Test.CoreGolden

  setup_all do
    %{golden: CoreGolden.load("time_formats_47.json")}
  end

  defp assert_instant_bits(actual, expected_json) do
    case expected_json["kind"] do
      "julian_date" ->
        assert {:julian_date, scale, jd_whole, fraction} = actual
        assert scale == expected_json["scale"]
        assert CoreGolden.bits(jd_whole) == CoreGolden.bits(expected_json["jd_whole"])
        assert CoreGolden.bits(fraction) == CoreGolden.bits(expected_json["fraction"])

      "nanos" ->
        assert {:nanos, scale, nanos} = actual
        assert scale == expected_json["scale"]
        assert nanos == String.to_integer(expected_json["nanos"])
    end
  end

  defp assert_ts_bits(%TimeScales{} = ts, exp) do
    assert CoreGolden.bits(ts.jd_whole) == CoreGolden.bits(exp["jd_whole"])
    assert CoreGolden.bits(ts.ut1_fraction) == CoreGolden.bits(exp["ut1_fraction"])
    assert CoreGolden.bits(ts.tt_fraction) == CoreGolden.bits(exp["tt_fraction"])
    assert CoreGolden.bits(ts.tdb_fraction) == CoreGolden.bits(exp["tdb_fraction"])
    assert CoreGolden.bits(ts.jd_ut1) == CoreGolden.bits(exp["jd_ut1"])
    assert CoreGolden.bits(ts.jd_tt) == CoreGolden.bits(exp["jd_tt"])
    assert CoreGolden.bits(ts.jd_tdb) == CoreGolden.bits(exp["jd_tdb"])
  end

  defp fnv1a_f64(hash, value) do
    <<b0, b1, b2, b3, b4, b5, b6, b7>> = <<value::float-little-64>>

    Enum.reduce([b0, b1, b2, b3, b4, b5, b6, b7], hash, fn byte, acc ->
      bxor(acc, byte) * 0x100000001B3 &&& 0xFFFFFFFFFFFFFFFF
    end)
  end

  test "TimeScales.from_tt_split and from_tt_split_validated match core bits", %{golden: golden} do
    tt_g = golden["time_scales_tt_split"]

    {:ok, ts_canon} = EOP.time_scales_from_tt_split(2_459_033.0, 0.228_272_370_692_795_07)
    assert_ts_bits(ts_canon, tt_g["canonical"])
    assert {:ok, ^ts_canon} = Time.time_scales_from_tt_split(2_459_033.0, 0.228_272_370_692_795_07)

    {:ok, ts_cancel} = EOP.time_scales_from_tt_split(2_459_033.0 + 1000.0, -1000.0 + 0.5)
    assert_ts_bits(ts_cancel, tt_g["cancelling"])

    assert {:error, %FrameTransformError{kind: :ut1_outside_coverage}} =
             EOP.time_scales_from_tt_split_validated(2_470_000.0, 0.25, :strict)

    {:ok, %{time_scales: ts_perm, degraded: :after_coverage}} =
      EOP.time_scales_from_tt_split_validated(2_470_000.0, 0.25, :permissive)

    assert_ts_bits(ts_perm, tt_g["validated_permissive"]["time_scales"])

    assert {:ok, %{time_scales: ^ts_perm, degraded: :after_coverage}} =
             Time.time_scales_from_tt_split_validated(2_470_000.0, 0.25, :permissive)

    assert {:error, %FrameTransformError{kind: :invalid_input}} = EOP.time_scales_from_tt_split(:nan, 0.0)

    assert {:error, %FrameTransformError{kind: :invalid_input}} =
             EOP.time_scales_from_tt_split_validated(2_459_033.0, 0.0, :bad)
  end

  test "ISO 8601 and RFC 3339 parse, format, precision options, and error positions match core", %{golden: golden} do
    iso = golden["iso8601"]
    [c_guar, c_leap, c_max] = iso["constants"]
    assert Iso8601.guaranteed_fractional_digits() == c_guar
    assert Iso8601.leap_second_guaranteed_fractional_digits() == c_leap
    assert Iso8601.max_fixed_fractional_digits() == c_max

    # Leap second with non-zero UTC offset
    {:ok, %Iso8601DateTime{} = dt} = Iso8601.parse_datetime("2017-01-01T01:59:60.5+02:00", :utc)
    lo = iso["leap_offset"]
    assert dt.scale == lo["scale"]
    assert {dt.year, dt.month, dt.day} == {lo["year"], lo["month"], lo["day"]}
    assert {dt.hour, dt.minute, dt.second, dt.attosecond} == {lo["hour"], lo["minute"], lo["second"], lo["attosecond"]}
    assert dt.offset_minutes == lo["offset_minutes"]
    assert dt.was_ordinal == lo["was_ordinal"]
    assert dt.was_end_of_day == lo["was_end_of_day"]
    assert dt.day_of_year == lo["day_of_year"]
    assert_instant_bits(dt.instant, lo["instant"])

    {:ok, ts} = Iso8601.to_time_scales(dt)
    assert_ts_bits(ts, lo["time_scales"])
    assert {:error, %FrameTransformError{kind: :invalid_input}} = Iso8601.to_time_scales(%{dt | year: 2000})

    # Ordinal date with 24:00:00 normalization on TT
    {:ok, dt_ord} = Iso8601.parse_datetime("2024-060 24:00:00.000", :tt)
    ord = iso["ordinal_24h"]
    assert {dt_ord.year, dt_ord.month, dt_ord.day, dt_ord.hour} == {ord["year"], ord["month"], ord["day"], ord["hour"]}
    assert dt_ord.was_ordinal == true
    assert dt_ord.was_end_of_day == true
    assert dt_ord.day_of_year == ord["day_of_year"]
    assert_instant_bits(dt_ord.instant, ord["instant"])
    assert {:ok, ord["fmt_tt_full"]} == Iso8601.format_full(dt_ord.instant)

    # RFC 3339 strict profile + formatting options
    {:ok, inst_rfc} = Iso8601.parse_instant("2024-07-04t12:34:56.12345678901z", :utc, Iso8601.Options.rfc3339())
    rfc = iso["rfc3339"]
    assert_instant_bits(inst_rfc, rfc["instant"])
    assert {:ok, rfc["fmt_fixed_6"]} == Iso8601.format_fixed(inst_rfc, 6)
    assert {:ok, rfc["fmt_full"]} == Iso8601.format_full(inst_rfc)

    assert {:ok, rfc["fmt_ord_space_nosuffix"]} ==
             Iso8601.format(inst_rfc,
               date_format: :ordinal,
               separator: :space,
               precision: {:fixed, 3},
               utc_suffix: :none
             )

    assert {:ok, rfc["fmt_fixed_6"]} == Iso8601.format(inst_rfc, FormatOptions.fixed(6))

    # Year 0000 and 9999 boundaries
    {:ok, y0} = Iso8601.parse_instant("0000-01-01T00:00:00Z", :utc)
    assert_instant_bits(y0, iso["year_0000"])
    {:ok, y9999} = Iso8601.parse_instant("9999-12-31T23:59:59.99999999999Z", :utc)
    assert_instant_bits(y9999, iso["year_9999"])

    # Every Iso8601Error variant preserves exact byte position and kind
    for err_case <- iso["errors"] do
      opts =
        if err_case["name"] == "missing_utc_designator",
          do: Iso8601.Options.rfc3339(),
          else: Iso8601.Options.new()

      assert {:error, %Iso8601.Error{} = err} =
               Iso8601.parse_datetime(err_case["text"], err_case["scale"], opts)

      assert err.kind == String.to_atom(err_case["name"])
      assert err.position == err_case["position"]
      assert Iso8601.Error.position(err) == err_case["position"]
      assert err.message == err_case["message"]
    end

    # Formatting error paths
    assert {:error, %Iso8601.Error{kind: :invalid_precision, position: nil, digits: 19, max: 18}} =
             Iso8601.format_fixed(inst_rfc, 19)

    assert {:error, %Iso8601.Error{kind: :unformattable_instant, position: nil}} =
             Iso8601.format_full({:julian_date, "UTC", 1.0e12, 0.0})
  end

  test "GpsCoord seconds, days, and ModifiedJulianDateSplit match core bits", %{golden: golden} do
    g = golden["gps_coord"]
    [jd_hex, mjd_val, jdn_val] = g["constants"]
    assert CoreGolden.bits(GpsCoord.gps_epoch_jd()) == CoreGolden.bits(jd_hex)
    assert GpsCoord.gps_epoch_mjd() == mjd_val
    assert GpsCoord.gps_epoch_jdn() == jdn_val

    {:ok, %Seconds{} = sec} = GpsCoord.seconds_new(:tt, 1_234_567_890, 0.123_456_789)
    {:ok, sec_inst} = GpsCoord.seconds_to_instant(sec)
    assert_instant_bits(sec_inst, g["seconds_inst"])

    {:ok, sec_back} = GpsCoord.seconds_from_instant(sec_inst)
    [s_scale, s_whole, s_frac_hex] = g["seconds_back"]
    assert {sec_back.scale, sec_back.whole_s} == {s_scale, s_whole}
    assert CoreGolden.bits(sec_back.frac_s) == CoreGolden.bits(s_frac_hex)

    {:ok, sec_f64} = GpsCoord.seconds_to_float(sec)
    assert CoreGolden.bits(sec_f64) == CoreGolden.bits(g["seconds_f64"])

    {:ok, sec_from_f} = GpsCoord.seconds_from_float(:gpst, 1_126_259_462.5)
    [sf_scale, sf_whole, sf_frac_hex] = g["seconds_from_f"]
    assert {sec_from_f.scale, sec_from_f.whole_s} == {sf_scale, sf_whole}
    assert CoreGolden.bits(sec_from_f.frac_s) == CoreGolden.bits(sf_frac_hex)

    {:ok, inst_from_f} = GpsCoord.instant_from_gps_coord_seconds(:gpst, 1_126_259_462.5)
    assert_instant_bits(inst_from_f, g["inst_from_f"])
    {:ok, f_back} = GpsCoord.instant_to_gps_coord_seconds(inst_from_f)
    assert CoreGolden.bits(f_back) == CoreGolden.bits(g["f_from_inst"])

    {:ok, %Days{} = days} = GpsCoord.days_new(:gpst, 7_300, 0.5)
    {:ok, days_inst} = GpsCoord.days_to_instant(days)
    assert_instant_bits(days_inst, g["days_inst"])
    {:ok, days_back} = GpsCoord.days_from_instant(days_inst)
    [d_scale, d_whole, d_frac_hex] = g["days_back"]
    assert {days_back.scale, days_back.days} == {d_scale, d_whole}
    assert CoreGolden.bits(days_back.fraction) == CoreGolden.bits(d_frac_hex)
    {:ok, days_f64} = GpsCoord.days_to_float(days)
    assert CoreGolden.bits(days_f64) == CoreGolden.bits(g["days_f64"])

    {:ok, %ModifiedJulianDateSplit{} = mjd} = GpsCoord.mjd_split_new(:tai, 60_310.0, 0.375)
    {:ok, mjd_inst} = GpsCoord.mjd_split_to_instant(mjd)
    assert_instant_bits(mjd_inst, g["mjd_inst"])
    {:ok, mjd_back} = GpsCoord.mjd_split_from_instant(mjd_inst)
    [m_scale, m_whole_hex, m_frac_hex] = g["mjd_back"]
    assert mjd_back.scale == m_scale
    assert CoreGolden.bits(mjd_back.mjd_whole) == CoreGolden.bits(m_whole_hex)
    assert CoreGolden.bits(mjd_back.fraction) == CoreGolden.bits(m_frac_hex)
    {:ok, mjd_f64} = GpsCoord.mjd_split_to_mjd(mjd)
    assert CoreGolden.bits(mjd_f64) == CoreGolden.bits(g["mjd_f64"])

    # Leap-second label refused on continuous GPS coordinates and MJD split
    {:ok, leap_inst} = Iso8601.parse_instant("2016-12-31T23:59:60.5Z", :utc)
    assert {:error, %TimeModelError{}} = GpsCoord.seconds_from_instant(leap_inst)
    assert {:error, %TimeModelError{}} = GpsCoord.days_from_instant(leap_inst)
    assert {:error, %TimeModelError{}} = GpsCoord.mjd_split_from_instant(leap_inst)
    assert {:error, %TimeModelError{field: "frac_s"}} = GpsCoord.seconds_new(:tt, 0, 1.0)
    assert {:error, %TimeModelError{field: "frac_s"}} = GpsCoord.seconds_new(:tt, 0, :nan)
  end

  test "CCSDS CDS and CUC time codes, P-fields, and error variants match core", %{golden: golden} do
    c = golden["ccsds"]
    [c_mjd, c_jd_hex, c_1950] = c["constants"]
    assert Ccsds.epoch_mjd() == c_mjd
    assert CoreGolden.bits(Ccsds.epoch_jd()) == CoreGolden.bits(c_jd_hex)
    assert Ccsds.agency_1950_epoch_mjd() == c_1950

    # CDS Annex A leap-second round-trip
    {:ok, utc_leap} = Iso8601.parse_instant("2016-12-31T23:59:60.500250Z", :utc)

    {:ok, %CdsTime{} = cds_leap} =
      Ccsds.cds_from_instant(utc_leap, epoch: :standard_1958, day_width: :bits_16, resolution: :microseconds)

    cl = c["cds_leap"]
    assert cds_leap.days == cl["days"]
    assert cds_leap.millis_of_day == cl["millis_of_day"]
    assert cds_leap.sub_millis == {:microseconds, 250}
    assert {:ok, cl["p_field_byte"]} == Ccsds.cds_p_field_byte(cds_leap)
    assert {:ok, cl["epoch_mjd"]} == Ccsds.cds_epoch_mjd(cds_leap)
    {:ok, wire} = Ccsds.encode_cds(cds_leap, include_p_field: true)
    assert Base.encode16(wire, case: :lower) == cl["wire_hex"]
    {:ok, wire_no_p} = Ccsds.encode_cds(cds_leap, include_p_field: false)
    assert Base.encode16(wire_no_p, case: :lower) == cl["no_p_hex"]
    assert {:ok, ^cds_leap} = Ccsds.decode_cds(wire)
    assert {:ok, ^cds_leap} = Ccsds.decode_cds(wire_no_p, implicit_p_field: cl["p_field_byte"])
    {:ok, cds_leap_inst} = Ccsds.cds_to_instant(cds_leap)
    assert_instant_bits(cds_leap_inst, cl["instant"])

    # CDS agency Level 2 with 24-bit day width and picoseconds
    {:ok, cds_agency} =
      Ccsds.cds_new({:agency, Ccsds.agency_1950_epoch_mjd()}, :bits_24, 2922, 12_345, {:picoseconds, 678_901_234})

    ca = c["cds_agency"]
    assert {:ok, ca["p_field_byte"]} == Ccsds.cds_p_field_byte(cds_agency)
    {:ok, %CdsPField{} = p_dec} = Ccsds.cds_p_field_from_byte(ca["p_field_byte"])
    assert p_dec.t_field_len == ca["t_field_len"]
    assert {:ok, ca["p_field_byte"]} == Ccsds.cds_p_field_to_byte(p_dec)
    {:ok, ca_wire} = Ccsds.encode_cds(cds_agency)
    assert Base.encode16(ca_wire, case: :lower) == ca["wire_hex"]
    assert {:ok, ^cds_agency} = Ccsds.decode_cds(ca_wire, agency_epoch_mjd: Ccsds.agency_1950_epoch_mjd())
    {:ok, ca_inst} = Ccsds.cds_to_instant(cds_agency)
    assert_instant_bits(ca_inst, ca["instant"])

    # CUC Level 1 standard 1958 TAI
    {:ok, tai_inst} = Iso8601.parse_instant("2017-01-01T00:00:36.5", :tai)
    {:ok, %CucTime{} = cuc_std} = Ccsds.cuc_from_instant(tai_inst, coarse_octets: 4, fine_octets: 2)
    cs = c["cuc_std"]
    assert cuc_std.coarse_seconds == cs["coarse_seconds"]
    assert cuc_std.fine_fraction == String.to_integer(cs["fine_fraction"])
    {:ok, cuc_wire} = Ccsds.encode_cuc(cuc_std, include_p_field: true)
    assert Base.encode16(cuc_wire, case: :lower) == cs["wire_hex"]
    {:ok, cuc_no_p} = Ccsds.encode_cuc(cuc_std, include_p_field: false)
    assert Base.encode16(cuc_no_p, case: :lower) == cs["no_p_hex"]
    assert {:ok, ^cuc_std} = Ccsds.decode_cuc(cuc_wire)
    {:ok, cuc_p} = Ccsds.cuc_p_field(cuc_std)
    assert {:ok, ^cuc_std} = Ccsds.decode_cuc(cuc_no_p, implicit_p_field: cuc_p)
    {:ok, cuc_inst} = Ccsds.cuc_to_instant(cuc_std)
    assert_instant_bits(cuc_inst, cs["instant"])

    # CUC Level 2 extended 2-octet P-field
    ce = c["cuc_ext"]
    {:ok, %CucPField{} = ext_p} = Ccsds.cuc_p_field_new(true, 5, 4, agency_reserved_bits: 2)
    assert ext_p.t_field_len == ce["t_field_len"]
    {:ok, ext_p_bytes} = Ccsds.cuc_p_field_to_bytes(ext_p)
    assert Base.encode16(ext_p_bytes, case: :lower) == ce["p_bytes_hex"]
    assert {:ok, {^ext_p, 2}} = Ccsds.cuc_p_field_from_bytes(ext_p_bytes)

    {:ok, cuc_ext} = Ccsds.cuc_new({:agency, :gpst, GpsCoord.gps_epoch_mjd()}, 5, 4, 1_400_000_000, 0x12345678)
    {:ok, ext_wire} = Ccsds.encode_cuc(cuc_ext)
    assert Base.encode16(ext_wire, case: :lower) == ce["wire_hex"]
    assert {:ok, ^cuc_ext} = Ccsds.decode_cuc(ext_wire, agency_epoch: {:gpst, GpsCoord.gps_epoch_mjd()})
    {:ok, ext_inst} = Ccsds.cuc_to_instant(cuc_ext)
    assert_instant_bits(ext_inst, ce["instant"])

    # All CcsdsTimeError variants
    assert {:error, %Ccsds.Error{kind: :empty_input}} = Ccsds.decode_cds(<<>>)

    assert {:error, %Ccsds.Error{kind: :truncated, expected_bytes: 9, actual_bytes: 2}} =
             Ccsds.decode_cds(<<0x41, 0x00>>)

    assert {:error, %Ccsds.Error{kind: :trailing_bytes}} = Ccsds.decode_cds(wire <> <<0x00>>)
    assert {:error, %Ccsds.Error{kind: :unsupported_code_id, code_id: 1}} = Ccsds.cds_p_field_from_byte(0x10)
    assert {:error, %Ccsds.Error{kind: :unsupported_extension}} = Ccsds.cds_p_field_from_byte(0xC0)
    assert {:error, %Ccsds.Error{kind: :reserved_submillis_code}} = Ccsds.cds_p_field_from_byte(0x43)
    assert {:error, %Ccsds.Error{kind: :missing_agency_epoch}} = Ccsds.decode_cds(ca_wire)

    assert {:error, %Ccsds.Error{kind: :invalid_counter, field: "days"}} =
             Ccsds.cds_new(:standard_1958, :bits_16, 70_000, 0)

    assert {:error, %Ccsds.Error{kind: :invalid_format, field: "coarse_octets"}} = Ccsds.cuc_p_field_new(false, 0, 0)
    assert {:error, %Ccsds.Error{kind: :unsupported_scale}} = Ccsds.cds_from_instant(tai_inst)
    assert {:error, %Ccsds.Error{kind: :unsupported_scale}} = Ccsds.cuc_from_instant(utc_leap)
    {:ok, bad_leap_cds} = Ccsds.cds_new(:standard_1958, :bits_16, 21_548, 86_400_500)
    assert {:error, %Ccsds.Error{kind: :invalid_leap_second}} = Ccsds.cds_to_instant(bad_leap_cds)
    {:ok, pre_1958} = Iso8601.parse_instant("1957-01-01T00:00:00Z", :utc)
    assert {:error, %Ccsds.Error{kind: :out_of_range}} = Ccsds.cds_from_instant(pre_1958)
  end

  test "Unix microsecond conversion matches engine TimeScales::from_utc bits across all 86,400 seconds of a day, Jan 1, and a leap-second boundary",
       %{golden: golden} do
    audit = golden["unix_micros_audit"]
    day_start_us = audit["day_start_us"]
    epochs = for s <- 0..86_399, do: day_start_us + s * 1_000_000

    {:ok, %{sun: sun_eci, moon: moon_eci}} = Sidereon.sun_moon_eci(epochs)
    {:ok, %{sun: sun_ecef, moon: moon_ecef}} = Sidereon.sun_moon_ecef(epochs)

    eci_hash =
      Enum.zip(sun_eci, moon_eci)
      |> Enum.reduce(0xCBF29CE484222325, fn {{sx, sy, sz}, {mx, my, mz}}, h ->
        Enum.reduce([sx, sy, sz, mx, my, mz], h, fn v, acc -> fnv1a_f64(acc, v) end)
      end)

    ecef_hash =
      Enum.zip(sun_ecef, moon_ecef)
      |> Enum.reduce(0xCBF29CE484222325, fn {{sx, sy, sz}, {mx, my, mz}}, h ->
        Enum.reduce([sx, sy, sz, mx, my, mz], h, fn v, acc -> fnv1a_f64(acc, v) end)
      end)

    assert Integer.to_string(eci_hash) == audit["full_day_eci_fnv1a"]
    assert Integer.to_string(ecef_hash) == audit["full_day_ecef_fnv1a"]

    # Jan 1 and leap-second boundary exact vectors
    boundary_epochs = Enum.map(audit["boundary_samples"], & &1["unix_us"])
    {:ok, %{sun: b_sun_eci, moon: b_moon_eci}} = Sidereon.sun_moon_eci(boundary_epochs)
    {:ok, %{sun: b_sun_ecef, moon: b_moon_ecef}} = Sidereon.sun_moon_ecef(boundary_epochs)

    Enum.zip([audit["boundary_samples"], b_sun_eci, b_moon_eci, b_sun_ecef, b_moon_ecef])
    |> Enum.each(fn {sample, {sex, sey, sez}, {mex, mey, mez}, {sfx, sfy, sfz}, {mfx, mfy, mfz}} ->
      Enum.zip([sex, sey, sez], sample["sun_eci"])
      |> Enum.each(fn {a, e} -> assert CoreGolden.bits(a) == CoreGolden.bits(e) end)

      Enum.zip([mex, mey, mez], sample["moon_eci"])
      |> Enum.each(fn {a, e} -> assert CoreGolden.bits(a) == CoreGolden.bits(e) end)

      Enum.zip([sfx, sfy, sfz], sample["sun_ecef"])
      |> Enum.each(fn {a, e} -> assert CoreGolden.bits(a) == CoreGolden.bits(e) end)

      Enum.zip([mfx, mfy, mfz], sample["moon_ecef"])
      |> Enum.each(fn {a, e} -> assert CoreGolden.bits(a) == CoreGolden.bits(e) end)
    end)
  end
end

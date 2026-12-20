defmodule Sidereon.EopTest do
  use ExUnit.Case, async: true

  alias Sidereon.Coordinates
  alias Sidereon.EOP
  alias Sidereon.EOP.{C04Table, EopFileError, FinalsTable, LeapSecondFile, TimeTables}
  alias Sidereon.GNSS.Data
  alias Sidereon.GNSS.Time
  alias Sidereon.Iau2006Rotation
  alias Sidereon.Iers2010EarthOrientationProvider
  alias Sidereon.PolarMotionSeriesEarthOrientationProvider
  alias Sidereon.Propagator.PropagationContext
  alias Sidereon.Test.CoreGolden

  @fixture_dir Path.expand("fixtures/eop", __DIR__)

  defp golden do
    CoreGolden.load("gnss_eop_47.json")["eop"]
  end

  defp assert_same_bits(actual, expected_hex), do: assert(CoreGolden.bits(actual) == CoreGolden.bits(expected_hex))

  defp assert_same_bits_list(actuals, expected_hexes) do
    assert length(actuals) == length(expected_hexes)
    Enum.zip(actuals, expected_hexes) |> Enum.each(fn {a, e} -> assert_same_bits(a, e) end)
  end

  defp assert_mat3_bits(actual, expected) do
    Enum.zip(actual, expected)
    |> Enum.each(fn {{a, b, c}, row} ->
      assert_same_bits_list([a, b, c], row)
    end)
  end

  test "parsers, TimeTables, providers, Iau2006Rotation, Coordinates, and Data catalog match core bit-for-bit" do
    ref = golden()

    finals_bytes = File.read!(Path.join(@fixture_dir, "finals2000A_all_excerpt.txt"))
    finals_1980_bytes = File.read!(Path.join(@fixture_dir, "finals_iau1980_excerpt.txt"))
    c04_20_bytes = File.read!(Path.join(@fixture_dir, "eopc04_20_excerpt.txt"))
    c04_14_bytes = File.read!(Path.join(@fixture_dir, "eopc04_14_iau2000_excerpt.txt"))
    leap_list_bytes = File.read!(Path.join(@fixture_dir, "iers_leap-seconds.list"))
    leap_dat_bytes = File.read!(Path.join(@fixture_dir, "Leap_Second.dat"))
    tai_utc_bytes = File.read!(Path.join(@fixture_dir, "tai-utc.dat"))

    assert {:ok, %FinalsTable{row_count: finals_n} = finals} = EOP.parse_finals2000a(finals_bytes)
    assert finals_n == ref["finals_row_count"]
    assert {:ok, %FinalsTable{row_count: f1980_n}} = EOP.parse_finals_iau1980(finals_1980_bytes)
    assert f1980_n == ref["finals_1980_row_count"]
    assert {:ok, %C04Table{row_count: c20_n} = c04_20} = EOP.parse_eop_20_c04(c04_20_bytes)
    assert c20_n == ref["c04_20_row_count"]
    assert {:ok, %C04Table{row_count: c14_n}} = EOP.parse_eop_14_c04(c04_14_bytes)
    assert c14_n == ref["c04_14_row_count"]

    assert {:ok, %LeapSecondFile{} = leap_list} = EOP.parse_leap_seconds_list(leap_list_bytes)
    assert length(leap_list.entries) == ref["leap_list_entry_count"]
    assert {:ok, %LeapSecondFile{} = leap_dat} = EOP.parse_iers_leap_second_dat(leap_dat_bytes)
    assert length(leap_dat.entries) == ref["leap_dat_entry_count"]
    assert {:ok, %LeapSecondFile{} = tai_utc} = EOP.parse_tai_utc_dat(tai_utc_bytes)
    assert length(tai_utc.entries) == ref["tai_utc_entry_count"]

    assert {:ok, drift_1965} = LeapSecondFile.tai_minus_utc_at_mjd(tai_utc, 38_761.0)
    assert_same_bits(drift_1965, ref["tai_utc_1965"])

    # TimeTables driving TimeScales and Coordinates
    assert {:ok, ut1_entries} = FinalsTable.to_ut1_entries(finals)
    assert {:ok, tables} = TimeTables.new(leap_list, ut1_entries)

    mid = ref["mid_row"]
    dt = {{mid["year"], mid["month"], mid["day"]}, {6, 30, 15}}

    assert {:ok, %{time_scales: ts, degraded: nil}} =
             Time.time_scales_from_utc_with_tables(tables, mid["year"], mid["month"], mid["day"], 6, 30, 15.0)

    assert_same_bits(ts.jd_whole, ref["time_scales"]["jd_whole"])
    assert_same_bits(ts.ut1_fraction, ref["time_scales"]["ut1_fraction"])
    assert_same_bits(ts.tt_fraction, ref["time_scales"]["tt_fraction"])
    assert_same_bits(ts.tdb_fraction, ref["time_scales"]["tdb_fraction"])
    assert_same_bits(ts.jd_ut1, ref["time_scales"]["jd_ut1"])
    assert_same_bits(ts.jd_tt, ref["time_scales"]["jd_tt"])
    assert_same_bits(ts.jd_tdb, ref["time_scales"]["jd_tdb"])

    assert {:ok, %{time_scales: ts_gpst, degraded: nil}} =
             Time.time_scales_from_scale_validated_with_tables(
               tables,
               :gpst,
               mid["year"],
               mid["month"],
               mid["day"],
               6,
               30,
               15.0
             )

    assert_same_bits(ts_gpst.jd_whole, ref["time_scales_gpst"]["jd_whole"])
    assert_same_bits(ts_gpst.tt_fraction, ref["time_scales_gpst"]["tt_fraction"])
    assert_same_bits(ts_gpst.ut1_fraction, ref["time_scales_gpst"]["ut1_fraction"])

    assert {:ok, gmst} = EOP.greenwich_mean_sidereal_time_radians(tables, dt)
    assert_same_bits(gmst, ref["gmst_rad"])

    assert {:ok, g2i_mat} = EOP.gcrs_to_itrs_matrix(tables, dt)
    assert_mat3_bits(g2i_mat, ref["gcrs_to_itrs_matrix"])

    assert {:ok, {ix, iy, iz}} =
             Coordinates.gcrs_to_itrs_with_tables(%{position: {6778.137, 1234.5, -2345.6}}, dt, tables)

    assert_same_bits_list([ix, iy, iz], ref["itrs_pos"])

    assert {:ok, {gx, gy, gz}} = Coordinates.itrs_to_gcrs_with_tables({ix, iy, iz}, dt, tables)
    assert_same_bits_list([gx, gy, gz], ref["gcrs_roundtrip"])

    teme_state = %{
      position: {5094.1801621, 6127.6446595, 6380.3445327},
      velocity: {-4.746131487, 0.785818041, 5.531931288}
    }

    assert {:ok, %{position: {tx, ty, tz}, velocity: {tvx, tvy, tvz}}} =
             Coordinates.teme_to_gcrs_with_tables(teme_state, dt, tables)

    assert_same_bits_list([tx, ty, tz], ref["teme_gcrs_pos"])
    assert_same_bits_list([tvx, tvy, tvz], ref["teme_gcrs_vel"])

    # Iers2010EarthOrientationProvider with caller-supplied leap seconds
    assert {:ok, iers_provider} = FinalsTable.to_iers2010_provider_with_leap_seconds(finals, leap_list)

    assert {:ok, iers_ori} =
             Iers2010EarthOrientationProvider.orientation_at_utc_mjd(iers_provider, mid["mjd_utc"], 21_600.0)

    assert_mat3_bits(iers_ori.gcrf_to_itrf_matrix, ref["iers_ori_gcrf_to_itrf"])

    assert {:ok, iers_samples} = FinalsTable.to_iers2010_samples(finals)
    assert {:ok, iers_direct} = Iers2010EarthOrientationProvider.new_with_leap_seconds(iers_samples, leap_list)
    assert Iers2010EarthOrientationProvider.equal?(iers_provider, iers_direct)

    # PolarMotionSeriesEarthOrientationProvider + PropagationContext integration
    assert {:ok, pm_provider} = FinalsTable.to_polar_motion_provider(finals, leap_list)
    pm_epoch = CoreGolden.f(ref["pm_epoch_tdb_s"])

    assert {:ok, {px, py}} =
             PolarMotionSeriesEarthOrientationProvider.polar_motion_at_tdb_seconds(pm_provider, pm_epoch)

    assert_same_bits_list([px, py], ref["pm_interp"])

    assert {:ok, pm_ori} = PolarMotionSeriesEarthOrientationProvider.orientation_at_tdb_seconds(pm_provider, pm_epoch)
    assert_mat3_bits(pm_ori.gcrf_to_itrf_matrix, ref["pm_ori_gcrf_to_itrf"])

    ctx = PropagationContext.new() |> PropagationContext.with_body_fixed_frame_provider(pm_provider)
    assert PropagationContext.ut1_departure(ctx) == nil

    # Iau2006Rotation interpolation & from_utc_with_leap_seconds
    assert {:ok, {before_s, after_s}} = FinalsTable.bracket_iers2010_samples(finals, mid["mjd_utc"])
    utc_jd = {2_400_000.5 + mid["mjd_utc"], 0.25}

    assert {:ok, {dut1, {ixp, iyp}}} =
             Iau2006Rotation.interpolate_eop_utc_with_leap_seconds(utc_jd, before_s, after_s, leap_list)

    assert_same_bits(dut1, ref["iau2006_interp_dut1_s"])
    assert_same_bits_list([ixp, iyp], ref["iau2006_interp_pm_rad"])

    assert {:ok, iau_rot} =
             Iau2006Rotation.from_utc_with_leap_seconds(utc_jd, before_s, after_s, leap_list)

    assert_mat3_bits(Iau2006Rotation.cirs_to_itrs_matrix(iau_rot), ref["iau2006_cirs_to_itrs"])

    # C04 conversion
    assert {:ok, c04_samples} = C04Table.to_iers2010_samples(c04_20)
    assert_same_bits(hd(c04_samples).xp_arcsec, ref["c04_sample0_xp_arcsec"])

    # Earth-orientation data catalog entries
    for entry <- ref["catalog"] do
      product = String.to_atom(entry["code"])
      assert {:ok, entry["filename"]} == Data.earth_orientation_filename(product)
      assert {:ok, entry["archive_url"]} == Data.earth_orientation_archive_url(product)
      assert {:ok, entry["cache_relpath"]} == Data.earth_orientation_cache_relpath(product)
    end

    assert {:error, {:unsupported_product, {:unknown_product_type, "no_such_eop_product"}}} =
             Data.earth_orientation_filename(:no_such_eop_product)
  end

  test "expired leap-seconds.list and invalid inputs produce expected statuses and errors" do
    expired_bytes = File.read!(Path.join(@fixture_dir, "nist_leap-seconds_expired.list"))
    assert {:ok, expired} = EOP.parse_leap_seconds_list(expired_bytes)
    assert {:ok, true} = LeapSecondFile.expired_at_mjd?(expired, 62_000)

    assert {:ok, {:expired, %{expires_mjd: _, days_expired: d}}} =
             LeapSecondFile.expiration_status_at_mjd(expired, 62_000)

    assert d > 0

    assert {:error, %EopFileError{kind: :empty}} = EOP.parse_finals2000a("")

    corrupted = Regex.replace(~r/^#h[ \t].*$/m, expired_bytes, "#h\t00000000 00000000 00000000 00000000 00000000")
    assert corrupted != expired_bytes
    assert {:error, %EopFileError{kind: :checksum_mismatch}} = EOP.parse_leap_seconds_list(corrupted)
  end
end

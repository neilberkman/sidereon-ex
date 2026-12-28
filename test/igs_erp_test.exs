defmodule Sidereon.GNSS.IgsErpTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.IgsErp
  alias Sidereon.GNSS.IgsErp.{ErpError, ErpEvalOptions, ErpValue, ZonalTideCorrection}
  alias Sidereon.Iers2010EarthOrientationProvider
  alias Sidereon.Test.CoreGolden

  @fixture_dir Path.expand("fixtures/igs_erp", __DIR__)

  defp golden do
    CoreGolden.load("gnss_eop_47.json")["igs_erp"]
  end

  defp assert_same_bits(actual, expected_hex), do: assert(CoreGolden.bits(actual) == CoreGolden.bits(expected_hex))

  defp assert_same_bits_list(actuals, expected_hexes) do
    assert length(actuals) == length(expected_hexes)
    Enum.zip(actuals, expected_hexes) |> Enum.each(fn {a, e} -> assert_same_bits(a, e) end)
  end

  test "constants and zonal-tide functions match core bit-for-bit" do
    ref = golden()
    assert IgsErp.ut1r_term_count() == 41
    assert IgsErp.ut1s_term_count() == 62
    assert is_float(IgsErp.arcsec_to_rad())

    t_jc = CoreGolden.f(ref["t_jc"])
    assert {:ok, {l, lp, f, d, omega}} = IgsErp.lunisolar_fundamental_arguments(t_jc)
    assert_same_bits_list([l, lp, f, d, omega], ref["fundamental_arguments"])

    assert {:ok, %ZonalTideCorrection{} = ut1r} = IgsErp.zonal_tide_ut1r_correction(t_jc)
    assert_same_bits(ut1r.dut1_s, ref["ut1r"]["dut1_s"])
    assert_same_bits(ut1r.dlod_s_d, ref["ut1r"]["dlod_s_d"])
    assert_same_bits(ut1r.domega_rad_s, ref["ut1r"]["domega_rad_s"])

    assert {:ok, %ZonalTideCorrection{} = ut1s} = IgsErp.zonal_tide_ut1s_correction(t_jc)
    assert_same_bits(ut1s.dut1_s, ref["ut1s"]["dut1_s"])
    assert_same_bits(ut1s.dlod_s_d, ref["ut1s"]["dlod_s_d"])
    assert_same_bits(ut1s.domega_rad_s, ref["ut1s"]["domega_rad_s"])

    assert {:error, %ErpError{kind: :invalid_input}} = IgsErp.zonal_tide_ut1r_correction(:nan)
  end

  test "IGS and COD ERP parsing, evaluation, zonal-tide restoration, and conversions match core bit-for-bit" do
    ref = golden()

    igs_bytes = File.read!(Path.join(@fixture_dir, "IGS0OPSFIN_20240350000_07D_01D_ERP.ERP"))
    cod_bytes = File.read!(Path.join(@fixture_dir, "COD0OPSFIN_20240350000_01D_01D_ERP.ERP"))

    assert {:ok, igs} = IgsErp.parse(igs_bytes)
    assert length(igs.records) == ref["igs_record_count"]

    assert {:ok, cod} = IgsErp.parse(cod_bytes)
    assert length(cod.records) == ref["cod_record_count"]

    eval_mjd = CoreGolden.f(ref["eval_mjd"])

    assert {:ok, %ErpValue{} = val} =
             IgsErp.evaluate_at_utc_mjd(igs, eval_mjd, %ErpEvalOptions{
               zonal_tide_policy: :restore_iers2010,
               out_of_range_policy: :strict
             })

    assert_same_bits(val.xp_rad, ref["eval"]["xp_rad"])
    assert_same_bits(val.yp_rad, ref["eval"]["yp_rad"])
    assert_same_bits(val.ut1_minus_utc_s, ref["eval"]["ut1_minus_utc_s"])
    assert_same_bits(val.ut1_minus_tai_s, ref["eval"]["ut1_minus_tai_s"])
    assert_same_bits(val.lod_s_d, ref["eval"]["lod_s_d"])

    assert {:ok, restored} = IgsErp.restore_zonal_tides(igs)
    assert_same_bits(hd(restored.records).ut1_s, ref["restored_rec0_ut1_s"])

    assert {:ok, samples} = IgsErp.to_iers2010_eop_samples(igs, :restore_iers2010)
    assert length(samples) == ref["iers2010_sample_count"]
    assert_same_bits(hd(samples).xp_arcsec, ref["iers2010_sample0_xp_arcsec"])
    assert_same_bits(hd(samples).ut1_minus_utc_s, ref["iers2010_sample0_ut1_minus_utc_s"])

    assert {:ok, %Iers2010EarthOrientationProvider{}} = IgsErp.to_iers2010_provider(igs, :restore_iers2010)

    # Daily samples are interpolated over at most 37 days
    [last_mjd | _] = igs_bytes |> String.split("\n", trim: true) |> List.last() |> String.split()
    late_mjd = :erlang.float_to_binary(String.to_float(last_mjd) + 38.0, decimals: 2)
    assert {:ok, gap} = IgsErp.parse(String.replace(igs_bytes, last_mjd, late_mjd))
    assert {:error, %ErpError{message: message}} = IgsErp.to_iers2010_eop_samples(gap, :restore_iers2010)
    assert message =~ "37 days"
    assert {:error, %ErpError{message: ^message}} = IgsErp.to_iers2010_provider(gap, :restore_iers2010)

    assert {:ok, pm_samples} = IgsErp.to_polar_motion_samples(igs)
    assert length(pm_samples) == ref["polar_motion_sample_count"]
    assert_same_bits(hd(pm_samples).xp_rad, ref["polar_motion_sample0_xp_rad"])

    assert {:error, %ErpError{kind: :empty_input}} = IgsErp.parse("")
  end

  test "regularized UT1R/LODR series refuses by default and restores zonal tides bit-for-bit" do
    ut1r_ref = golden()["made_up_ut1r"]
    ut1r_bytes = File.read!(Path.join(@fixture_dir, "made_up_ut1r_10007.erp"))

    assert {:ok, ut1r} = IgsErp.parse_bytes(ut1r_bytes)
    assert length(ut1r.records) == ut1r_ref["record_count"]
    assert IgsErp.has_zonal_tides_removed?(ut1r)
    assert ut1r.header.ut1_convention == :ut1r_minus_utc
    assert ut1r.header.lod_convention == :lod_r

    eval_mjd = CoreGolden.f(ut1r_ref["eval_mjd"])
    eval_epoch = ~U[1999-03-07 18:00:00Z]

    # Strict default refuses regularized series across evaluation and conversion entry points.
    assert {:error, %ErpError{kind: :zonal_tides_removed}} = IgsErp.evaluate(ut1r, eval_epoch)
    assert {:error, %ErpError{kind: :zonal_tides_removed}} = IgsErp.evaluate_with_options(ut1r, eval_epoch)
    assert {:error, %ErpError{kind: :zonal_tides_removed}} = IgsErp.evaluate_at_utc_mjd(ut1r, eval_mjd)
    assert {:error, %ErpError{kind: :zonal_tides_removed}} = IgsErp.to_iers2010_eop_samples(ut1r)
    assert {:error, %ErpError{kind: :zonal_tides_removed}} = IgsErp.to_iers2010_provider(ut1r)

    # Non-no-op restoration updates both UT1 and LOD to match core bits.
    assert {:ok, restored} = IgsErp.restore_zonal_tides(ut1r)
    refute IgsErp.has_zonal_tides_removed?(restored)
    assert_same_bits(hd(ut1r.records).ut1_s, ut1r_ref["raw_rec0_ut1_s"])
    assert_same_bits(hd(ut1r.records).lod_s_d, ut1r_ref["raw_rec0_lod_s_d"])
    assert_same_bits(hd(restored.records).ut1_s, ut1r_ref["restored_rec0_ut1_s"])
    assert_same_bits(hd(restored.records).lod_s_d, ut1r_ref["restored_rec0_lod_s_d"])
    assert hd(restored.records).ut1_s != hd(ut1r.records).ut1_s
    assert hd(restored.records).lod_s_d != hd(ut1r.records).lod_s_d

    assert {:ok, %ErpValue{zonal_tides_restored: true} = val} =
             IgsErp.evaluate_at_utc_mjd(ut1r, eval_mjd, zonal_tide_policy: :restore_iers2010)

    assert_same_bits(val.xp_rad, ut1r_ref["eval"]["xp_rad"])
    assert_same_bits(val.yp_rad, ut1r_ref["eval"]["yp_rad"])
    assert_same_bits(val.ut1_minus_utc_s, ut1r_ref["eval"]["ut1_minus_utc_s"])
    assert_same_bits(val.ut1_minus_tai_s, ut1r_ref["eval"]["ut1_minus_tai_s"])
    assert_same_bits(val.lod_s_d, ut1r_ref["eval"]["lod_s_d"])

    assert {:ok, samples} = IgsErp.to_iers2010_eop_samples(ut1r, :restore_iers2010)
    assert hd(samples).mjd_utc == ut1r_ref["sample0_mjd_utc"]
    assert_same_bits(hd(samples).ut1_minus_utc_s, ut1r_ref["sample0_ut1_minus_utc_s"])
    assert_same_bits(hd(samples).lod_s, ut1r_ref["sample0_lod_s"])

    assert {:ok, %Iers2010EarthOrientationProvider{} = provider} =
             IgsErp.to_iers2010_provider(ut1r, :restore_iers2010, :zero)

    assert {:ok, ori} =
             Iers2010EarthOrientationProvider.orientation_at_utc_mjd(provider, ut1r_ref["sample0_mjd_utc"], 21_600.0)

    Enum.zip(ori.gcrf_to_itrf_matrix, ut1r_ref["provider_gcrf_to_itrf"])
    |> Enum.each(fn {{a, b, c}, row} -> assert_same_bits_list([a, b, c], row) end)
  end

  test "GFZ UT1-TAI instant evaluation, out-of-coverage refusal, and RTKLIB extrapolation match core bit-for-bit" do
    gfz_ref = golden()["gfz_tai"]
    gfz_bytes = File.read!(Path.join(@fixture_dir, "GFZ0OPSFIN_20240350000_07D_01D_ERP.ERP"))

    assert {:ok, gfz} = IgsErp.parse(gfz_bytes)
    assert length(gfz.records) == gfz_ref["record_count"]
    assert gfz.header.ut1_convention == :ut1_minus_tai
    refute IgsErp.has_zonal_tides_removed?(gfz)

    [y, mo, d, h, mi, s] = gfz_ref["eval_utc"]
    eval_epoch = {{y, mo, d}, {h, mi, s}}
    assert {:ok, %ErpValue{extrapolated: false, zonal_tides_restored: false} = val} = IgsErp.evaluate(gfz, eval_epoch)
    assert_same_bits(val.xp_rad, gfz_ref["eval"]["xp_rad"])
    assert_same_bits(val.yp_rad, gfz_ref["eval"]["yp_rad"])
    assert_same_bits(val.ut1_minus_utc_s, gfz_ref["eval"]["ut1_minus_utc_s"])
    assert_same_bits(val.ut1_minus_tai_s, gfz_ref["eval"]["ut1_minus_tai_s"])
    assert_same_bits(val.lod_s_d, gfz_ref["eval"]["lod_s_d"])

    [oy, omo, od, oh, omi, os] = gfz_ref["oob_utc"]
    oob_epoch = {{oy, omo, od}, {oh, omi, os}}

    assert {:error, %ErpError{kind: :out_of_coverage}} = IgsErp.evaluate(gfz, oob_epoch)

    assert {:error, %ErpError{kind: :out_of_coverage}} =
             IgsErp.evaluate_with_options(gfz, oob_epoch, out_of_range_policy: :strict)

    assert {:ok, %ErpValue{extrapolated: true} = extrap} =
             IgsErp.evaluate_with_options(gfz, oob_epoch, ErpEvalOptions.rtklib_compatible())

    assert_same_bits(extrap.xp_rad, gfz_ref["extrap"]["xp_rad"])
    assert_same_bits(extrap.yp_rad, gfz_ref["extrap"]["yp_rad"])
    assert_same_bits(extrap.ut1_minus_utc_s, gfz_ref["extrap"]["ut1_minus_utc_s"])
    assert_same_bits(extrap.ut1_minus_tai_s, gfz_ref["extrap"]["ut1_minus_tai_s"])
    assert_same_bits(extrap.lod_s_d, gfz_ref["extrap"]["lod_s_d"])
  end
end

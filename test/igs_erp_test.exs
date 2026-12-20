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

  defp assert_same_bits(actual, expected_hex),
    do: assert(CoreGolden.bits(actual) == CoreGolden.bits(expected_hex))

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

    assert {:ok, pm_samples} = IgsErp.to_polar_motion_samples(igs)
    assert length(pm_samples) == ref["polar_motion_sample_count"]
    assert_same_bits(hd(pm_samples).xp_rad, ref["polar_motion_sample0_xp_rad"])

    assert {:error, %ErpError{kind: :empty_input}} = IgsErp.parse("")
  end
end

defmodule Sidereon.FrameCatalogPlateMotionTest do
  use ExUnit.Case, async: true

  alias Sidereon.FrameCatalog

  alias Sidereon.FrameCatalog.{
    HelmertRates,
    OriginRateBias,
    PlateMotionModel,
    PlateRotationPole,
    PlateVelocityEnu,
    TectonicPlate,
    TerrestrialDisplacementM,
    TerrestrialState
  }

  alias Sidereon.Test.CoreGolden

  setup_all do
    {:ok, golden: CoreGolden.load("geodesy_47.json")["plate_motion"]}
  end

  test "plate lookup, model metadata, poles, and origin-rate bias match engine goldens", %{golden: g} do
    assert length(TectonicPlate.all()) == 13
    assert TectonicPlate.code(:eurasia) == "EURA"
    assert TectonicPlate.name(:north_america) == "North America"
    assert TectonicPlate.from_name("EURA") == :eurasia
    assert TectonicPlate.from_name("North-America") == :north_america
    assert is_nil(TectonicPlate.from_name("ATLANTIS"))

    assert PlateMotionModel.reference_frame(:itrf2014_pmm) == :itrf2014
    assert PlateMotionModel.reference_frame(:itrf2020_pmm) == :itrf2020
    assert PlateMotionModel.reference_frame(:itrf2020_pmm_rotation_only) == :itrf2020
    assert String.contains?(PlateMotionModel.provenance(:itrf2014_pmm), "2017")
    assert String.contains?(PlateMotionModel.provenance(:itrf2020_pmm), "2023")

    assert length(FrameCatalog.itrf2014_pmm_poles()) == g["itrf2014_pole_count"]
    assert length(FrameCatalog.itrf2020_pmm_poles()) == g["itrf2020_pole_count"]
    assert is_nil(PlateMotionModel.pole(:itrf2014_pmm, :amuria))
    assert is_nil(PlateMotionModel.origin_rate_bias(:itrf2014_pmm))
    assert is_nil(PlateMotionModel.origin_rate_bias(:itrf2020_pmm_rotation_only))

    %OriginRateBias{} = orb = FrameCatalog.itrf2020_pmm_origin_rate_bias()
    assert orb.translation_m_per_year === CoreGolden.tuple3(g["orb_m_per_year"])
    assert orb.translation_mm_per_year === CoreGolden.tuple3(g["orb_mm_per_year"])

    %PlateRotationPole{} = pole = PlateMotionModel.pole(:itrf2020_pmm, :eurasia)
    assert pole.omega_rad_per_year === CoreGolden.tuple3(g["pole_eura_omega_rad_per_year"])
    assert %HelmertRates{translation_mm_per_year: {0.37, 0.35, 0.74}} = pole.helmert_rates
  end

  test "plate_velocity, ENU velocity, displacement, propagation, and transform_between_epochs match engine bits", %{
    golden: g
  } do
    wtzr = {4_075_580.685, 931_853.662, 4_801_568.046}
    alic = {-4_052_052.735, 4_212_835.980, -2_545_104.589}

    assert FrameCatalog.plate_velocity(wtzr, :eurasia, :itrf2014_pmm) === {:ok, CoreGolden.tuple3(g["v_wtzr_2014"])}
    assert FrameCatalog.plate_velocity(wtzr, "EURA", :itrf2020_pmm) === {:ok, CoreGolden.tuple3(g["v_wtzr_2020"])}

    assert FrameCatalog.plate_velocity(wtzr, :eurasia, :itrf2020_pmm_rotation_only) ===
             {:ok, CoreGolden.tuple3(g["v_wtzr_2020_rot"])}

    assert {:ok, %PlateVelocityEnu{} = enu} = FrameCatalog.plate_velocity_enu(alic, :australia, :itrf2020_pmm)
    assert PlateVelocityEnu.as_tuple(enu) === CoreGolden.tuple3(g["enu_alic_2020"])

    assert {:ok, %TerrestrialDisplacementM{} = disp} =
             FrameCatalog.plate_displacement(wtzr, :eurasia, :itrf2020_pmm, 2010.0, 2025.0)

    assert TerrestrialDisplacementM.as_tuple(disp) === CoreGolden.tuple3(g["disp_wtzr"])

    assert FrameCatalog.propagate_position_on_plate(wtzr, :eurasia, :itrf2014_pmm, 2015.0, 2025.0) ===
             {:ok, CoreGolden.tuple3(g["prop_wtzr"])}

    assert {:ok, %TerrestrialState{} = st1} =
             FrameCatalog.transform_between_epochs(wtzr, :itrf2014, 2010.0, :itrf2020, 2025.0, :eurasia, :itrf2020_pmm)

    assert st1.position_m === CoreGolden.tuple3(g["xform_14_to_20_pos"])
    assert st1.velocity_m_per_year === CoreGolden.tuple3(g["xform_14_to_20_vel"])

    assert {:ok, %TerrestrialState{} = st2} =
             FrameCatalog.transform_between_epochs(
               wtzr,
               :itrf2020,
               2020.0,
               :etrf2020,
               2026.0,
               :eurasia,
               :itrf2020_pmm_rotation_only
             )

    assert st2.position_m === CoreGolden.tuple3(g["xform_20_to_etrf_pos"])
    assert st2.velocity_m_per_year === CoreGolden.tuple3(g["xform_20_to_etrf_vel"])
  end

  test "invalid plates, missing plate in model, polar axis, and non-finite inputs return typed errors" do
    wtzr = {4_075_580.685, 931_853.662, 4_801_568.046}

    assert {:error, %{kind: :invalid_input, field: "plate"}} =
             FrameCatalog.plate_velocity(wtzr, :amuria, :itrf2014_pmm)

    assert {:error, %{kind: :invalid_input, field: "plate"}} =
             FrameCatalog.plate_velocity(wtzr, "UNKNOWN", :itrf2020_pmm)

    assert {:error, %{kind: :invalid_input, field: "position"}} =
             FrameCatalog.plate_velocity_enu({0.0, 0.0, 0.0}, :eurasia, :itrf2020_pmm)

    assert {:error, %{kind: :invalid_input, field: "position"}} =
             FrameCatalog.plate_velocity_enu({0.0, 0.0, 6_356_752.0}, :eurasia, :itrf2020_pmm)

    assert {:error, %{kind: :invalid_input}} =
             FrameCatalog.plate_displacement(wtzr, :eurasia, :itrf2020_pmm, :nan, 2025.0)

    assert {:error, :invalid_frame} =
             FrameCatalog.transform_between_epochs(wtzr, :bogus, 2010.0, :itrf2020, 2025.0, :eurasia, :itrf2020_pmm)
  end
end

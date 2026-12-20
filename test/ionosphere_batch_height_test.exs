defmodule Sidereon.IonosphereBatchHeightTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Ionosphere
  alias Sidereon.GNSS.Ionosphere.{SlantEvaluation, SlantPolicy, SlantRequest}
  alias Sidereon.Test.CoreGolden

  @fixtures Path.expand("fixtures", __DIR__)
  @golden CoreGolden.load("positioning_47.json")["iono_batch_height"]

  test "ionex_slant_batch and scalar entry points forward receiver height_m bit-for-bit" do
    {:ok, ionex} = Ionosphere.load_ionex(Path.join(@fixtures, @golden["fixture"]))
    lat_deg = CoreGolden.f(@golden["lat_deg"])
    lon_deg = CoreGolden.f(@golden["lon_deg"])
    azimuth_deg = CoreGolden.f(@golden["azimuth_deg"])
    elevation_deg = CoreGolden.f(@golden["elevation_deg"])
    [y, mo, d, h, mi, s] = @golden["epoch"]
    epoch = {{y, mo, d}, {h, mi, s}}
    freq_hz = CoreGolden.f(@golden["frequency_hz"])
    height_424 = CoreGolden.f(@golden["height_elevated_m"])

    # Default SlantRequest.new/6 preserves 0.0 m receiver height.
    req_default = SlantRequest.new(lat_deg, lon_deg, azimuth_deg, elevation_deg, epoch, freq_hz)
    assert req_default.height_m == 0.0

    # Struct literal without :height_m also defaults to 0.0 m.
    req_struct = %SlantRequest{
      lat_deg: lat_deg,
      lon_deg: lon_deg,
      azimuth_deg: azimuth_deg,
      elevation_deg: elevation_deg,
      epoch: epoch,
      frequency_hz: freq_hz
    }

    assert req_struct.height_m == 0.0

    # Explicit receiver height via SlantRequest.new/7 changes the pierce-point slant delay.
    req_424 = SlantRequest.new(lat_deg, lon_deg, azimuth_deg, elevation_deg, epoch, freq_hz, height_424)
    assert req_424.height_m == height_424

    {:ok, [{:ok, %SlantEvaluation{delay_m: batch_0}}, {:ok, %SlantEvaluation{delay_m: batch_424}}]} =
      Ionosphere.ionex_slant_batch(ionex, [req_default, req_424])

    assert CoreGolden.bits(batch_0) == CoreGolden.bits(@golden["delay_height_0_m"])
    assert CoreGolden.bits(batch_424) == CoreGolden.bits(@golden["delay_height_424_m"])
    assert batch_0 != batch_424

    # Scalar ionex_slant_delay/7,8 and ionex_slant_evaluation/7,8,9 agree bit-for-bit.
    {:ok, scalar_0} = Ionosphere.ionex_slant_delay(ionex, lat_deg, lon_deg, azimuth_deg, elevation_deg, epoch, freq_hz)

    {:ok, scalar_424} =
      Ionosphere.ionex_slant_delay(ionex, lat_deg, lon_deg, azimuth_deg, elevation_deg, epoch, freq_hz, height_424)

    {:ok, %SlantEvaluation{delay_m: eval_424}} =
      Ionosphere.ionex_slant_evaluation(
        ionex,
        lat_deg,
        lon_deg,
        azimuth_deg,
        elevation_deg,
        epoch,
        freq_hz,
        %SlantPolicy{},
        height_424
      )

    assert CoreGolden.bits(scalar_0) == CoreGolden.bits(@golden["delay_height_0_m"])
    assert CoreGolden.bits(scalar_424) == CoreGolden.bits(@golden["delay_height_424_m"])
    assert CoreGolden.bits(eval_424) == CoreGolden.bits(@golden["delay_height_424_m"])

    # Invalid height_m on a batch row fails only that row with {:invalid_request_field, :height_m, _}.
    bad_req = %{req_default | height_m: :not_a_number}

    {:ok, [{:error, {:invalid_request_field, :height_m, :not_a_number}}, {:ok, %SlantEvaluation{delay_m: ok_424}}]} =
      Ionosphere.ionex_slant_batch(ionex, [bad_req, req_424])

    assert CoreGolden.bits(ok_424) == CoreGolden.bits(@golden["delay_height_424_m"])
  end
end

defmodule Sidereon.GNSS.Nmea47Test do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.NMEA
  alias Sidereon.GNSS.NMEA.{Gns, Hdt, Message, ParseOptions, ProprietarySentence, Rot, Ths}
  alias Sidereon.Test.CoreGolden

  @fixture_dir Path.expand("fixtures/nmea", __DIR__)

  defp golden do
    CoreGolden.load("gnss_eop_47.json")["nmea"]
  end

  test "parse_messages decodes gpsd excerpt including GNS, HDT, THS, ROT, and proprietary sentences" do
    ref = golden()
    bytes = File.read!(Path.join(@fixture_dir, "gpsd_325_excerpt.nmea"))

    assert {:ok, %{messages: messages, diagnostics: diag}} = NMEA.parse_messages(bytes)
    assert length(messages) == ref["gpsd_message_count"]
    assert length(diag.skips) == ref["gpsd_skip_count"]
    assert length(diag.warnings) == ref["gpsd_warning_count"]

    kinds = Enum.map(messages, & &1.kind)
    assert :gns in kinds
    assert :hdt in kinds
    assert :ths in kinds
    assert :rot in kinds
    assert :proprietary in kinds

    gns_msg = Enum.find(messages, &(&1.kind == :gns))
    assert %Gns{} = gns_msg.body
    assert {:valid, _byte} = gns_msg.checksum
    assert Message.into_sentence(gns_msg) == nil
    assert Gns.mode_for_system(gns_msg.body, :gps) != nil
    assert Gns.mode_for_system(gns_msg.body, :sbas) == nil

    prop_msg = Enum.find(messages, &(&1.kind == :proprietary))
    assert %ProprietarySentence{} = prop_msg.body
    assert prop_msg.talker == nil
    assert ProprietarySentence.manufacturer_id(prop_msg.body) == prop_msg.body.manufacturer_id
    assert ProprietarySentence.sentence_code(prop_msg.body) == prop_msg.body.sentence_code
  end

  test "parse_message honors allow_proprietary and require_checksum options" do
    assert {:ok, %{message: %Message{kind: :proprietary, body: %ProprietarySentence{} = prop}}} =
             NMEA.parse_message("$PUBX,00*33\r\n")

    assert prop.talker == "PUBX"
    assert prop.fields == ["00"]
    assert prop.manufacturer_id == "UBX"
    assert prop.sentence_code == ""
    assert prop.checksum == {:valid, 0x33}

    assert {:error, reason} =
             NMEA.parse_message("$PUBX,00*33\r\n", %ParseOptions{allow_proprietary: false})

    assert reason =~ "proprietary"

    assert {:ok, %{message: %Message{kind: :hdt, checksum: {:missing, _}}}} =
             NMEA.parse_message("$GPHDT,274.07,T\r\n", require_checksum: false)

    assert {:error, _} =
             NMEA.parse_message("$GPHDT,274.07,T\r\n", require_checksum: true)

    assert {:error, _} = NMEA.parse_message("$GPHDT,274.07,T*03\r\n", unknown_option: true)
  end

  test "writers match core goldens exactly and round-trip cleanly" do
    ref = golden()

    assert {:ok, gns_line} =
             NMEA.write_gns("GN", %Gns{mode_indicator: List.duplicate(:no_fix, 6), satellites_used: 0})

    assert gns_line == ref["write_gns"]

    assert {:ok, hdt_line} = NMEA.write_hdt("GP", %Hdt{heading_true_deg: 274.07})
    assert hdt_line == ref["write_hdt"]

    assert {:ok, ths_line} = NMEA.write_ths("GN", %Ths{heading_true_deg: 244.28, mode: :autonomous})
    assert ths_line == ref["write_ths"]

    assert {:ok, rot_line} = NMEA.write_rot("AP", %Rot{rate_of_turn_deg_min: 0.013, status: :valid})
    assert rot_line == ref["write_rot"]

    assert {:ok, vtg_line} =
             NMEA.write_vtg("GP",
               course_true_deg: 140.88,
               speed_kn: 8.04,
               speed_kmh: 14.89,
               faa_mode: "D"
             )

    assert vtg_line == ref["write_vtg"]

    assert {:ok, gst_line} =
             NMEA.write_gst("GN",
               time: "181141.00",
               rms_range_residual_m: 46.0,
               latitude_sigma_m: 4.7,
               longitude_sigma_m: 1.9,
               altitude_sigma_m: 5.3
             )

    assert gst_line == ref["write_gst"]

    assert {:ok, prop_cs} = NMEA.write_proprietary(talker: "PUBX", fields: ["00"])
    assert prop_cs == ref["write_proprietary_checksummed"]

    assert {:ok, prop_nocs} =
             NMEA.write_proprietary(talker: "PSRFEPE", fields: ["12.5"], include_checksum: false)

    assert prop_nocs == ref["write_proprietary_checksumless"]

    # Checksum mismatch and non-finite inputs are rejected cleanly
    assert {:error, msg} =
             NMEA.write_proprietary(talker: "PUBX", fields: ["00"], checksum: {:valid, 0x00})

    assert msg =~ "checksum"
    assert {:error, _} = NMEA.write_hdt("GP", heading_true_deg: :nan)
    assert {:error, _} = NMEA.write_hdt("GP", heading_true_deg: 361.0)
    assert {:error, _} = NMEA.write_rot("GP", rate_of_turn_deg_min: :infinity)
  end
end

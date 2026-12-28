defmodule Sidereon.GNSS.RINEX.CrinexStreamTest do
  @moduledoc "The records of a Hatanaka file, and changes of the header of an observation file."
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.RINEX.CrinexStream
  alias Sidereon.GNSS.RINEX.Observations

  @obs Path.join(__DIR__, "fixtures/obs")
  @v3 Path.join(@obs, "ESBC00DNK_R_20201770000_01D_30S_MO_trim")
  @v1 Path.join(@obs, "algo0010_2015001_v1_trim")

  test "holds the values of the observation file" do
    text = File.read!(@v3 <> ".crx")
    assert {:ok, %CrinexStream{version: 3} = stream} = CrinexStream.parse(text)
    {:ok, obs} = Observations.parse(File.read!(@v3 <> ".rnx"))
    assert List.last(stream.header) =~ "END OF HEADER"

    [{:epoch, first} | _] = stream.records
    assert length(stream.records) == length(Observations.epochs(obs))
    assert first.descriptor =~ "> 2020"
    {:ok, rows} = Observations.values(obs, 0)

    rows = Map.new(rows)
    assert length(first.satellites) == map_size(rows)

    for %{satellite: satellite, values: values, flags: flags} <- first.satellites do
      observations = Map.fetch!(rows, satellite)
      assert length(values) == length(observations)
      assert is_binary(flags)

      for {value, observation} <- Enum.zip(values, observations) do
        assert value == (observation.value && round(observation.value * 1000))
      end
    end
  end

  test "is written as a file that expands to the same text" do
    for path <- [@v3, @v1] do
      text = File.read!(path <> ".crx")
      {:ok, stream} = CrinexStream.parse(text)
      assert {:ok, written} = CrinexStream.encode(stream)
      assert Observations.decode_crinex(written) == Observations.decode_crinex(text)
      assert {:ok, ^stream} = CrinexStream.parse(written)
    end
  end

  test "refuses a stream that would read back as another one" do
    {:ok, stream} = CrinexStream.parse(File.read!(@v3 <> ".crx"))
    [{:epoch, first} | rest] = stream.records
    fewer = %{stream | records: [{:epoch, %{first | satellites: tl(first.satellites)}} | rest]}
    assert {:error, {:not_representable, _}} = CrinexStream.encode(fewer)
    assert {:error, _} = CrinexStream.encode(%{stream | version: 2})
    assert {:error, _} = CrinexStream.encode(%{stream | records: [:epoch]})
    assert {:error, _} = CrinexStream.parse("not a file")
  end

  describe "the header of an observation file" do
    setup do
      {:ok, obs: Observations.load!(@v3 <> ".rnx")}
    end

    test "takes stated fields and keeps the others", %{obs: obs} do
      before = Observations.header(obs)

      assert {:ok, edited, changes} =
               Observations.edit_header(obs,
                 marker_name: "OTHER",
                 marker_number: :none,
                 receiver: {"12", "SEPT POLARX5", "5.3.0"},
                 antenna: {"7", "SEPCHOKE_B3E6   NONE"},
                 antenna_height_m: 0.15,
                 approx_position_m: {3_582_105, 532_589.5, 5_232_754.75}
               )

      header = Observations.header(edited)
      assert header.marker_name == "OTHER"
      assert header.marker_number == nil
      assert header.receiver.version == "5.3.0"
      assert header.observer == before.observer
      assert Observations.antenna_delta_hen(edited) == {0.15, 0.0, 0.0}
      assert Observations.header(obs) == before
      assert %{field: "MARKER NAME", old_value: old, new_value: "OTHER", warning: nil} = hd(changes)
      assert old == before.marker_name

      {:ok, text} = Observations.to_rinex_string(edited)
      {:ok, again} = Observations.parse(text)
      assert Observations.header(again).marker_name == "OTHER"
    end

    test "changes all fields or none", %{obs: obs} do
      long = String.duplicate("x", 61)

      assert {:error, {:invalid_header_field, "MARKER NAME", reason}} =
               Observations.edit_header(obs, agency: "SDFE", marker_name: long)

      assert is_binary(reason)

      assert {:error, {:invalid_header_field, "APPROX POSITION XYZ", _}} =
               Observations.edit_header(obs, approx_position_m: {1.0, 2, 3.0})

      assert {:error, {:invalid_field, :receiver}} = Observations.edit_header(obs, receiver: "SEPT")
      assert {:error, {:invalid_field, :antenna_height_m}} = Observations.edit_header(obs, antenna_height_m: "high")
      assert {:error, {:invalid_option, :marker}} = Observations.edit_header(obs, marker: "A")
      assert {:ok, _obs, [%{warning: warning}]} = Observations.edit_header(obs, marker_type: "ELEPHANT")
      assert warning =~ "marker type"
    end
  end
end

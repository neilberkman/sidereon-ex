defmodule Sidereon.GNSS.RINEX.ClockTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Ionosphere.Epoch
  alias Sidereon.GNSS.RINEX.Clock
  alias Sidereon.Test.CoreGolden

  @clk File.read!(Path.join(__DIR__, "fixtures/clk/edge_bias.clk"))
  @bias CoreGolden.load("defaults.json")["clock"]

  setup do
    path =
      Path.join(
        System.tmp_dir!(),
        "sidereon_clock_test_#{System.unique_integer([:positive])}.clk"
      )

    File.write!(path, @clk)
    on_exit(fn -> File.rm(path) end)
    {:ok, path: path}
  end

  describe "load!/1 and clock_s/3" do
    test "parse/1 strictly parses satellite records" do
      assert {:ok, clock} = Clock.parse(@clk)
      assert Map.keys(clock.series) |> Enum.sort() == ["G05", "G24"]
    end

    test "parses AS satellite records and ignores AR receiver records", ctx do
      clock = Clock.load!(ctx.path)
      assert Map.keys(clock.series) |> Enum.sort() == ["G05", "G24"]
    end

    test "returns the exact bias at a record epoch", ctx do
      clock = Clock.load!(ctx.path)
      assert {:ok, bias} = Clock.clock_s(clock, "G05", ~N[2026-05-13 00:00:30.000000])
      assert bias === CoreGolden.f(@bias["node"])
    end

    test "linearly interpolates between two records", ctx do
      clock = Clock.load!(ctx.path)
      assert {:ok, bias} = Clock.clock_s(clock, "G24", ~N[2026-05-13 00:00:15.000000])
      assert bias === CoreGolden.f(@bias["middle"])
    end

    test "parses records with no bias sigma column", ctx do
      clock = Clock.load!(ctx.path)
      assert {:ok, bias} = Clock.clock_s(clock, "G24", ~N[2026-05-13 00:00:00.000000])
      assert bias === CoreGolden.f(@bias["first"])
    end

    test "returns :no_clock for an unknown satellite", ctx do
      clock = Clock.load!(ctx.path)
      assert {:error, :no_clock} = Clock.clock_s(clock, "G99", ~N[2026-05-13 00:00:15.000000])
    end

    test "holds edge biases for up to 900 seconds", ctx do
      clock = Clock.load!(ctx.path)
      assert {:ok, before} = Clock.clock_s(clock, "G05", ~N[2026-05-12 23:59:00.000000])
      assert {:ok, after_edge} = Clock.clock_s(clock, "G05", ~N[2026-05-13 00:16:00.000000])
      assert before === CoreGolden.f(@bias["before"])
      assert after_edge === CoreGolden.f(@bias["after"])
      assert is_nil(@bias["outside"])
      assert {:error, :no_clock} = Clock.clock_s(clock, "G05", ~N[2026-05-13 01:00:00.000000])
    end

    test "serializes and writes RINEX clock text", ctx do
      clock = Clock.load!(ctx.path)

      # The text is the product's authority: the unedited product is restated
      # byte for byte, the AR record and header lines included.
      assert {:ok, text} = Clock.to_rinex_string(clock)
      assert text == @clk

      assert {:ok, reparsed} = Clock.parse(text)
      assert reparsed.series == clock.series

      out =
        Path.join(
          System.tmp_dir!(),
          "sidereon_clock_write_test_#{System.unique_integer([:positive])}.clk"
        )

      on_exit(fn -> File.rm(out) end)

      assert :ok = Clock.write(clock, out)
      assert {:ok, loaded} = Clock.load(out)
      assert loaded.series == clock.series
    end
  end

  describe "load/1" do
    test "returns an error tuple for a missing file" do
      assert {:error, _reason} = Clock.load("/nonexistent/sidereon_clock.clk")
    end
  end

  describe "parse_lossy/1 and load_lossy/1" do
    test "strict parsing reports malformed rows while lossy parsing skips them" do
      text = """
      AS G05  2026 05 13 00 00  0.000000  1   1.0e-04
      AS G06  2026 05 13 00 00  bad-second  1   2.0e-04
      """

      assert {:error, {:bad_field, %{line: 2, field: "second", value: "bad-second"}}} =
               Clock.load(write_tmp_clock!(text))

      assert {:ok, clock} = Clock.parse_lossy(text)
      assert Map.keys(clock.series) == ["G05"]

      # The unreadable line is kept with its typed diagnostic and restated.
      assert [%Clock.Diagnostic{line: 2, error: {:bad_field, %{field: "second"}}}] = Clock.diagnostics(clock)
      assert Clock.to_rinex_string(clock) == {:ok, text}

      assert {:ok, bias} = Clock.clock_s(clock, "G05", ~N[2026-05-13 00:00:00.000000])
      assert <<bias::float-64>> == <<1.0e-4::float-64>>
      assert {:error, :no_clock} = Clock.clock_s(clock, "G06", ~N[2026-05-13 00:00:00.000000])
    end

    test "load_lossy/1 returns an empty clock when every row is malformed" do
      path = write_tmp_clock!("AS G05  2026 05 13 00 00  0.000000  1\n")

      assert {:ok, %Clock{series: %{}}} = Clock.load_lossy(path)
    end
  end

  defp write_tmp_clock!(text) do
    path =
      Path.join(
        System.tmp_dir!(),
        "sidereon_clock_lossy_test_#{System.unique_integer([:positive])}.clk"
      )

    File.write!(path, text)
    on_exit(fn -> File.rm(path) end)
    path
  end

  test "a UTC bias beside a leap second is the same for every split Julian date" do
    utc = &Epoch.julian_date("UTC", &1, &2)

    # Noon before and after the second inserted at the end of 2016.
    {:ok, clock} =
      Clock.from_clock_points("UTC", %{
        "G01" => [
          %Clock.Point{epoch: utc.(2_457_753.5, 0.5), bias_s: 0.0},
          %Clock.Point{epoch: utc.(2_457_754.5, 0.5), bias_s: 86_401.0}
        ]
      })

    for {whole, fraction} <- [{2_457_753.5, 0.75}, {2_457_754.25, 0.0}, {2_457_754.5, -0.25}] do
      assert Clock.clock_s(clock, "G01", utc.(whole, fraction)) == {:ok, 21_600.0}
    end
  end
end

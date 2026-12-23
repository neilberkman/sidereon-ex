defmodule Sidereon.TimeConversionSourcesTest do
  @moduledoc """
  Time conversions belong to `sidereon-core`. This test reads the package's
  sources for the constants and unit steps a hand-written conversion is made of
  and refuses every line that is not in
  `test/fixtures/time_conversion_allowed_lines.txt`, where each group of lines
  stands under the reason it may stay.
  """
  use ExUnit.Case, async: true

  @root Path.expand("..", __DIR__)
  @allowed "test/fixtures/time_conversion_allowed_lines.txt"

  # Days in seconds (also in milliseconds to nanoseconds), the Julian dates of
  # J2000, the Unix epoch, the MJD origin and the GPS epoch, the Unix seconds of
  # the GPS epoch and of J2000, and the names such constants go by.
  @constant ~r/(?<![\w.])(?:86_?400(?:_?000){0,3}|2_?451_?54[45]|2_?440_?58[78]|2_?400_?000|2_?444_?24[45]|315_?964_?800|946_?(?:684|727|728)_?\d{3})(?:\.\d+)?(?!\w)|\w*_PER_DAY\b|\bJ2000_JD\b|\b\w*(?:UNIX|MJD)_EPOCH_JDN?\b/

  # A step of 1e6 or 1e9 between units of a time count, or of 3600 to hours.
  @number "(?:1_?000_?000(?:_?000)?(?:\\.0+)?|1(?:\\.0*)?e\\+?[69]|1(?:\\.0*)?e-[69]|3_?600(?:\\.0+)?)(?!\\w)"
  @step Regex.compile!(
          "[*/%]\\s*#{@number}|" <>
            "\\b(?:div|rem|mod|floor_div|div_euclid|rem_euclid|checked_mul)\\((?:[^()]*,\\s*)?#{@number}\\s*\\)"
        )

  test "no source line converts a time by hand" do
    found =
      for path <- sources(), line <- code_lines(path, File.read!(Path.join(@root, path))), suspicious?(line) do
        {path, line}
      end

    allowed = allowed_lines()

    assert found -- allowed == [],
           "use a conversion of sidereon-core, or list the line with its reason in #{@allowed}"

    assert allowed -- found == [], "remove the lines that are gone from #{@allowed}"
  end

  test "a planted conversion is found" do
    planted = [
      {"lib/planted.ex", "jd = unix_us / 86_400_000_000 + 2_440_587.5"},
      {"lib/planted.ex", "seconds = (jd_whole - 2_451_545.0) * 86_400.0 + jd_fraction * 86_400.0"},
      {"lib/planted.ex", "j2000_s = unix_s - 946_728_000"},
      {"lib/planted.ex", "mjd = jd - 2_400_000.5"},
      {"lib/planted.ex", "unix_s = div(unix_us, 1_000_000)"},
      {"lib/planted.ex", "unix_us = Float.round(unix_s * 1.0e6)"},
      {"lib/planted.ex", "sod = hour * 3600 + minute * 60 + second"},
      {"native/planted.rs", "let nanos = seconds.checked_mul(1_000_000_000)?;"},
      {"native/planted.rs", "let day = nanos.div_euclid(NANOS_PER_DAY);"},
      {"native/planted.rs", "let jd = J2000_JD + t;"},
      {"native/planted.rs", "let hour = second_of_day / 3600;"}
    ]

    for {path, line} <- planted do
      assert [^line] = Enum.filter(code_lines(path, "  #{line}\n"), &suspicious?/1)
    end
  end

  test "comments and documentation are not read, code between them is" do
    elixir = """
    @moduledoc \"\"\"
    One day has 86400 seconds.
    \"\"\"
    # 86400
    @day 86_400
    """

    assert code_lines("lib/planted.ex", elixir) == ["@day 86_400"]
    assert code_lines("native/planted.rs", "/// 86400\n// 86400\nlet day = 86_400;\n") == ["let day = 86_400;"]
  end

  defp sources do
    for pattern <- ["lib/**/*.ex", "native/sidereon_nif/src/**/*.rs"],
        path <- Path.wildcard(Path.join(@root, pattern)),
        do: Path.relative_to(path, @root)
  end

  defp suspicious?(line), do: line =~ @constant or line =~ @step

  defp code_lines(path, text) do
    lines = text |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    if Path.extname(path) == ".ex",
      do: elixir_code(lines),
      else: Enum.reject(lines, &String.starts_with?(&1, "//"))
  end

  defp elixir_code(lines) do
    {code, _in_doc?} =
      Enum.flat_map_reduce(lines, false, fn line, in_doc? ->
        cond do
          in_doc? -> {[], line != ~s(""")}
          line =~ ~r/^@(?:doc|moduledoc|typedoc)\s+(?:~S)?"""/ -> {[], true}
          line =~ ~r/^(?:#|@(?:doc|moduledoc|typedoc)\s)/ -> {[], false}
          true -> {[line], false}
        end
      end)

    code
  end

  # Unindented lines name a file, `# ` lines give the reason for those below.
  defp allowed_lines do
    @root
    |> Path.join(@allowed)
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.reduce({nil, nil, []}, fn
      "# " <> reason, {_reason, _path, lines} ->
        {reason, nil, lines}

      "    " <> line, {reason, path, lines} when is_binary(reason) and is_binary(path) ->
        {reason, path, [{path, line} | lines]}

      path, {reason, _path, lines} ->
        {reason, path, lines}
    end)
    |> elem(2)
  end
end

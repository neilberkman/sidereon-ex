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

  # Values that only a time conversion has much use for, whatever way they are
  # written: a day in seconds to nanoseconds, a week, half a day and an hour in
  # seconds, a day in minutes, a million and a billion and their inverses, the
  # Julian dates of J2000, the Unix epoch, the MJD origin and the GPS epoch, the
  # Unix seconds of the GPS epoch and of J2000, the Gregorian seconds of the Unix
  # epoch, and TT less TAI and less GPST.
  @values MapSet.new([
            86_400.0,
            8.64e7,
            8.64e10,
            8.64e13,
            604_800.0,
            43_200.0,
            3_600.0,
            1_440.0,
            1.0e6,
            1.0e9,
            1.0e-6,
            1.0e-9,
            2_451_545.0,
            2_451_544.0,
            2_451_544.5,
            2_440_587.0,
            2_440_587.5,
            2_440_588.0,
            2_400_000.0,
            2_400_000.5,
            2_444_244.0,
            2_444_244.5,
            2_444_245.0,
            315_964_800.0,
            946_684_800.0,
            62_167_219_200.0,
            32.184,
            51.184
          ])

  # J2000 in Unix seconds is 946_728_000 less the offset of the time scale.
  @j2000_unix_s 946_727_000..946_729_000

  @literal ~r/(?<!\w)(?<!(?<!\.)\.)(\d[\d_]*(?:\.\d[\d_]*)?(?:e[+-]?\d+)?)\.?(?:_?[iuf](?:8|16|32|64|128|size))?(?!\w)/i

  # The names such constants go by.
  @constant ~r/(?<![A-Za-z])(?i:(?:seconds?|secs?|millis|micros|nanos|ticks|minutes|hours)_per_\w+)|\w*_PER_DAY\b|\bJ2000_JD\b|\w*(?:UNIX|MJD)_EPOCH_JDN?\b|_MINUS_(?:UTC|TAI|GPST)\w*/

  # Steps of 60, of 24 and of a power of ten.
  @small "(?:60|24)(?:\\.0*)?(?:_?[iuf]\\d+)?"
  @step Regex.compile!(
          "(?:[*/%]|\\bKernel\\.[*/]\\()\\s*#{@small}(?![\\w.])|(?<![\\w.])#{@small}\\s*\\*|" <>
            "(?:mul|div|rem|mod|div_euclid|rem_euclid|div_ceil)\\((?:[^()]*,\\s*)?#{@small}\\s*\\)|" <>
            "\\b10(?:\\.0*)?(?:_?[iuf]\\d+)?\\.pow[if]?\\(|\\bpow\\(\\s*10(?:\\.0*)?\\s*,|(?<![\\w.])10(?:\\.0*)?\\s*\\*\\*"
        )

  # A thousand is a time step beside the name of a time.
  @thousands MapSet.new([1.0e3, 1.0e-3])
  @time_name ~r/(?<![a-z])(?:s|ms|us|ns|[mun]?secs?|seconds?|milli\w*|micro\w*|nano\w*|unix|time|sod|tow|elapsed|duration|ticks?)(?![a-z])/i

  # The offsets between the time scales, beside the name of a scale.
  @offset ~r/(?:[-+]\s*|(?:\+|-|add|sub)\((?:[^()]*,\s*)?)(?:14|18|19|33|37)(?:\.0*)?(?:_?[iuf]\d+)?(?![\w.])|(?<![\w.])(?:14|18|19|33|37)(?:\.0*)?(?:_?[iuf]\d+)?\s*[-+]/
  @scale_name ~r/(?<![a-z])(?:unix|utc|gpst?|tai|tt|tdb|bdt|gst|leap\w*)(?![a-z])/i

  # The two parts of a split time put together.
  @joined ~r/\b\w*(?:whole|day|jd1|jd_?hi)\w*\s*\+\s*\w*(?:frac|jd2|jd_?lo)\w*/i

  # Conversions of the standard libraries.
  @library ~r/:timer\.(?:seconds|minutes|hours|hms)\(|:calendar\.\w*(?:gregorian|seconds|system_time)\w*|\bgregorian_seconds\(|\bconvert_time_unit\(|\bDuration::from_(?:secs|micros|nanos)\w*/

  test "no source line converts a time by hand" do
    found =
      for path <- sources(), line <- code_lines(path, File.read!(Path.join(@root, path))), suspicious?(line) do
        {path, line}
      end

    allowed = allowed_lines()

    refused = found -- allowed

    assert refused == [],
           "use a conversion of sidereon-core, or list the line with its reason in #{@allowed}:\n" <>
             Enum.map_join(refused, "\n", fn {path, line} -> "#{path}: #{line}" end)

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
      {"native/planted.rs", "let hour = second_of_day / 3600;"},
      {"lib/planted.ex", "days = seconds / (24.0 * 3600.0)"},
      {"lib/planted.ex", "seconds = hours * 60 * 60 * 24"},
      {"lib/planted.ex", "seconds = 24 * hours_per_day"},
      {"lib/planted.ex", "minutes = div(seconds, 60)"},
      {"lib/planted.ex", "ns = us * 1_000"},
      {"lib/planted.ex", "ms = 1.0e3 * seconds"},
      {"lib/planted.ex", "ms = us |> div(1000)"},
      {"lib/planted.ex", "seconds = 1.0e-3 * elapsed_ms"},
      {"lib/planted.ex", "seconds = 8.64e4 * d"},
      {"lib/planted.ex", "seconds = days |> Kernel.*(86_400)"},
      {"lib/planted.ex", "@day_us 86_400_000_000"},
      {"lib/planted.ex", "@billion 1_000_000_000"},
      {"lib/planted.ex", "ns = s * Integer.pow(10, 9)"},
      {"lib/planted.ex", "ns = s * 10 ** 9"},
      {"lib/planted.ex", "us = :math.pow(10, 6) * s"},
      {"lib/planted.ex", "t = unix - 9.46728e8"},
      {"lib/planted.ex", "t = unix - 946_727_935.816"},
      {"lib/planted.ex", "jd = 2.451545e6 + x"},
      {"lib/planted.ex", "jd = 24.515445e5 + x"},
      {"lib/planted.ex", "tt = tai + 32.184"},
      {"lib/planted.ex", "tt = gps + 51.184"},
      {"lib/planted.ex", "gps = unix + 18"},
      {"lib/planted.ex", "tai = 37 + utc_s"},
      {"lib/planted.ex", "tai = gpst_s |> Kernel.+(19)"},
      {"lib/planted.ex", "week = div(gps_s, 604_800)"},
      {"lib/planted.ex", "days = minutes / 1440"},
      {"lib/planted.ex", "noon = midnight + 43_200"},
      {"lib/planted.ex", "jd = jd_whole + jd_fraction"},
      {"lib/planted.ex", "ms = :timer.hours(24)"},
      {"lib/planted.ex", "s = :calendar.datetime_to_gregorian_seconds(utc)"},
      {"lib/planted.ex", "s = System.convert_time_unit(us, :microsecond, :second)"},
      {"lib/planted.ex", "for s <- 0..86_400, do: s"},
      {"native/planted.rs", "let ns = us.saturating_mul(1_000);"},
      {"native/planted.rs", "let ms = us / 1_000;"},
      {"native/planted.rs", "let ns = s * 1_000_000_000_i64;"},
      {"native/planted.rs", "let us = s.wrapping_mul(1_000_000);"},
      {"native/planted.rs", "let s = ns / 10_i64.pow(9);"},
      {"native/planted.rs", "let s = ns as f64 / 10f64.powi(9);"},
      {"native/planted.rs", "let s = d * 86400f64;"},
      {"native/planted.rs", "let s = d * 86_400.;"},
      {"native/planted.rs", "let s = us as f64 * 1E-6;"},
      {"native/planted.rs", "let gps = unix.checked_add(18)?;"},
      {"native/planted.rs", "const SCALE: i64 = 1_000_000;"},
      {"native/planted.rs", "let t = whole + fraction;"},
      {"native/planted.rs", "let s = Duration::from_micros(us).as_secs_f64();"}
    ]

    for {path, line} <- planted do
      assert [^line] = Enum.filter(code_lines(path, "  #{line}\n"), &suspicious?/1)
    end
  end

  test "other numbers are not found" do
    lines = [
      "x = Enum.at(row, 18) + 1",
      "radius_m = height_km * 1000.0",
      "tolerance = 1.0e-10",
      "mask = 0x3600",
      "x = point.1000",
      "defp pad(n), do: String.pad_leading(n, 24)"
    ]

    assert Enum.filter(lines, &suspicious?/1) == []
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

  defp suspicious?(line) do
    values = literals(line)

    Enum.any?(values, &(&1 in @values or trunc(&1) in @j2000_unix_s)) or
      line =~ @constant or line =~ @step or line =~ @joined or line =~ @library or
      (Enum.any?(values, &(&1 in @thousands)) and line =~ @time_name) or
      (line =~ @offset and line =~ @scale_name)
  end

  defp literals(line) do
    for [_, digits] <- Regex.scan(@literal, line) do
      {value, _rest} = digits |> String.replace("_", "") |> Float.parse()
      value
    end
  end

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

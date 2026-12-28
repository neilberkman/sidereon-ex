# Conjunction Screening

Screen two satellites for close approaches over a time window.
Validated against the Iridium 33 / Cosmos 2251 collision of 2009.

## Basic Conjunction Search

`Sidereon.Conjunction.find_tca_candidates/7` returns every local minimum of the distance
between two element sets inside a window. The ends of the window are UTC Julian dates as
`{whole, fraction}`.

```elixir
to_jd = fn datetime ->
  jd = DateTime.to_unix(datetime, :microsecond) / 86_400.0e6 + 2_440_587.5
  {Float.floor(jd), jd - Float.floor(jd)}
end

window_start = ~U[2024-01-01 12:00:00Z]
window_end = DateTime.add(window_start, 1, :day)

{:ok, candidates} =
  Sidereon.Conjunction.find_tca_candidates(line1a, line2a, line1b, line2b,
    to_jd.(window_start), to_jd.(window_end))

for candidate <- candidates, candidate.miss_distance_km < 50.0 do
  hours = Float.round(candidate.tca_seconds_since_window_start / 3600, 1)
  IO.puts("TCA: +#{hours}h | Miss distance: #{Float.round(candidate.miss_distance_km, 2)} km")
end
```

## Historical Validation: Iridium 33 / Cosmos 2251

The most famous orbital collision occurred on 2009-02-10 at ~16:56 UTC.
Using the last TLEs before the event:

```elixir
{iridium1, iridium2} = {
  "1 24946U 97051C   09040.78448243 +.00000153 +00000-0 +47668-4 0  9994",
  "2 24946 086.3994 121.7028 0002288 085.1644 274.9812 14.34219863597336"
}

{cosmos1, cosmos2} = {
  "1 22675U 93036A   09040.49834364 -.00000001  00000-0  95251-5 0  9996",
  "2 22675 074.0355 019.4646 0016027 098.7014 261.5952 14.31135643817415"
}

# Search 2 days from the epoch of the Iridium element set
window_start = ~U[2009-02-09 18:49:39Z]
window_end = DateTime.add(window_start, 2, :day)

{:ok, candidates} =
  Sidereon.Conjunction.find_tca_candidates(iridium1, iridium2, cosmos1, cosmos2,
    to_jd.(window_start), to_jd.(window_end))

# Find the closest approach
closest = Enum.min_by(candidates, & &1.miss_distance_km)
tca = DateTime.add(window_start, round(closest.tca_seconds_since_window_start), :second)
IO.puts("Closest approach: #{tca}, #{Float.round(closest.miss_distance_km, 2)} km")
```

SGP4 with TLE data cannot predict the exact collision point (TLE
accuracy is ~1 km at epoch and degrades over time), but it consistently
finds the closest approach within 1 minute of the known collision time
and within a few kilometers.

## Screening a Constellation

`Sidereon.Conjunction.screen_tca_catalog_parallel/5` screens all pairs of a catalog. It
discards the pairs whose orbits cannot come close before it searches the others.

```elixir
{:ok, response} = Sidereon.GNSS.Data.fetch_celestrak_gp({:group, "stations"}, :two_line)

catalog =
  for record <- response.records, {:tle, tle} <- [record.payload] do
    {String.slice(tle.line1, 2, 5), {tle.line1, tle.line2}}
  end

window_start = DateTime.utc_now()
window_end = DateTime.add(window_start, 1, :day)

{:ok, report} =
  Sidereon.Conjunction.screen_tca_catalog_parallel(catalog, to_jd.(window_start),
    to_jd.(window_end), 25.0)

for hit <- Enum.take(Enum.sort_by(report.hits, & &1.candidate.miss_distance_km), 10) do
  hours = Float.round(hit.candidate.tca_seconds_since_window_start / 3600, 1)
  miss_km = Float.round(hit.candidate.miss_distance_km, 1)
  IO.puts("#{hit.primary_name} × #{hit.secondary_name}: #{miss_km} km at +#{hours}h")
end

# The satellites that could not be propagated, with the reason
report.errors
```

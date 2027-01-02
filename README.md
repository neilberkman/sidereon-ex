# sidereon

[![Hex.pm](https://img.shields.io/badge/hex-v4.18.0-blue.svg)](https://hex.pm/packages/sidereon)
[![HexDocs](https://img.shields.io/badge/hex-docs-blue.svg)](https://hexdocs.pm/sidereon)
[![Run in Livebook](https://livebook.dev/badge/v1/blue.svg)](https://livebook.dev/run?url=https://github.com/neilberkman/sidereon-ex/blob/main/sidereon.livemd)

GNSS and astrodynamics for Elixir: propagate satellites, predict passes, solve
precise positions (SPP / RTK / PPP / DGNSS), screen for conjunctions, and
convert between coordinate frames and time scales.

This is the Elixir interface to **sidereon**, a GNSS and astrodynamics engine
written in Rust. The numerics run in that engine and ship to you as a
[Rustler](https://github.com/rusterlium/rustler) **precompiled NIF**: adding the
dependency downloads a prebuilt binary for your platform, so there is no Rust
toolchain to install and nothing to compile. You write ordinary Elixir, with
plain `DateTime` and map structures in and typed structs out.

This release uses `sidereon` 4.18.0 and `sidereon-core` 4.18.0 from crates.io.

The engine is reference-validated. The SGP4 propagator is a port of David
Vallado's reference implementation, bit-exact to it; frames and time are checked
against Skyfield and IERS; the positioning stack is checked against IGS products.

## Install

Add `:sidereon` to your dependencies in `mix.exs`:

```elixir
def deps do
  [{:sidereon, "~> 4.18"}]
end
```

Releases ship precompiled NIFs for common Linux, macOS, and Windows targets and
download automatically, so no Rust build is needed. On glibc Linux, a
`portable` artifact variant zig-linked against a glibc 2.17 floor is
available for old-glibc hosts and zig-based packaging pipelines (e.g.
Burrito): opt in at compile time with `SIDEREON_PORTABLE_NIF=1` or
`config :sidereon, portable_nif: true`. The musl (Alpine) artifacts are
already self-contained; in a bare `FROM alpine` runtime stage, `apk add
libgcc` is the only system dependency. To force a source build,
install a Rust toolchain, set `SIDEREON_BUILD=1`, and activate Sidereon's
optional Rustler dependency in the consuming application:

```elixir
def deps do
  [
    {:sidereon, "~> 4.18"},
    {:rustler, ">= 0.0.0", optional: true}
  ]
end
```


### musl and cross-libc packaging

`rustler_precompiled` selects its artifact from the **build host's** target
triple, not from the artifact you are ultimately producing. Publishing musl
builds does not protect against this, because selection happens before the
published set is consulted.

The trap: a glibc build host (Debian/Ubuntu CI, or the builder stage of a
multi-stage Dockerfile) producing a musl output - an Alpine image, a
self-extracting release, Nerves firmware - resolves to
`x86_64-unknown-linux-gnu`, downloads that `.so`, and packages it. **The build
succeeds.** The failure appears later, on the target machine, as an opaque
`load_nif` error that reads like a broken library rather than a build-host libc
mismatch.

If you package for a libc other than your build host's, build the NIF from
source on a host matching the target:

```elixir
def deps do
  [
    {:sidereon, "~> 4.18"},
    {:rustler, ">= 0.0.0", optional: true}
  ]
end
```

with `SIDEREON_BUILD=1` set for that build. Sidereon logs an explicit
diagnosis at application start when it detects that the packaged artifact's
libc does not match the running system, naming this section - but it can only
report the mismatch, not prevent it, because by then the wrong artifact is
already packaged.

## SP3 writer return values in 3.0

Before 3.0, `Sidereon.GNSS.SP3.to_sp3_string/2` returned the text directly, so
callers could pass it to byte-oriented functions such as `:zlib.gzip/1`:

```elixir
text = Sidereon.GNSS.SP3.to_sp3_string(sp3)
compressed = :zlib.gzip(text)
```

In 3.0, `to_sp3_string/2` returns `{:ok, binary}` or
`{:error, {tag, fields}}`; `to_iodata/2` returns `{:ok, iodata}` or the same
typed refusal. Unwrap the success value before using it:

```elixir
case Sidereon.GNSS.SP3.to_sp3_string(sp3) do
  {:ok, text} -> {:ok, :zlib.gzip(text)}
  {:error, {tag, fields}} -> {:error, {:sp3_write_refused, tag, fields}}
end
```

The same change applies to `to_iodata/2`. Before 3.0, a call site could pass
its result straight to an iodata consumer:

```elixir
iodata = Sidereon.GNSS.SP3.to_iodata(sp3)
compressed = :zlib.gzip(iodata)
```

In 3.0, unwrap the result and handle the typed refusal:

```elixir
case Sidereon.GNSS.SP3.to_iodata(sp3) do
  {:ok, iodata} -> {:ok, :zlib.gzip(iodata)}
  {:error, {tag, fields}} -> {:error, {:sp3_write_refused, tag, fields}}
end
```

Other products can still hold a value finer than the SP3 columns and return
`{:error, {:record_value_not_representable, fields}}`, where `fields` identifies
the field, satellite, and epoch. The strict writer refuses that value rather
than rounding it. Callers can preserve the named error and its fields as above,
or match the tag and fields to handle a particular refusal. See the
[complete 3.0 release notes](CHANGELOG.md#300---2026-10-04).

### Explicit rounding in 3.0.5

For a product that needs record-field rounding, use
`Sidereon.GNSS.SP3.to_sp3_string_with_rounding/2`. It returns
`{:ok, text, report}`; the report maps the eight position, velocity and clock
fields to maximum absolute changes in SI units. Header fields and epochs retain
the strict checks. `Sidereon.GNSS.Data.write_sp3_with_rounding/3` writes that
text atomically and returns `{:ok, path, report}`.

Merges from column-grid inputs keep derived record values on the SP3 grid,
including mean and median combinations. Accuracy metadata has its own
representability requirements, addressed below.

### Accuracy metadata in 3.0.6

SP3 accuracy exponents depend on the position and clock bases in the header.
Merging products now selects bases that preserve retained standard deviations
exactly when possible, including an input with unspecified bases followed by one
with known accuracy. Strict writers still refuse incompatible accuracy metadata.

An explicit accuracy conversion is available when exact encoding is impossible:

```elixir
case Sidereon.GNSS.SP3.to_sp3_string_with_accuracy_rounding(sp3, :conservative) do
  {:ok, text, %{record_values: values, accuracy_sigmas: sigmas}} ->
    {:ok, :zlib.gzip(text), values, sigmas}

  {:error, {:accuracy_not_representable, fields}} ->
    {:error, {:accuracy_not_representable, fields}}

  {:error, reason} ->
    {:error, reason}
end
```

The required `:conservative` policy chooses the smallest finite output standard
deviation at least as large as each source value. `accuracy_sigmas` reports the
maximum absolute change per field: position and clock range in metres, velocity
and clock rate in metres per second. Unknown metadata and sentinels retain their
meaning. Values beyond the finite output range remain errors. The source product
is unchanged, and the existing eight-field numeric rounding report is unchanged.

For atomic gzip file output, use
`Sidereon.GNSS.Data.write_sp3_with_accuracy_rounding(sp3, path, :conservative, gzip: true)`.
It returns `{:ok, path, report}` or a typed error; writer refusal preserves an
existing destination file.
Higher-precision inputs can still require the opt-in rounding writer.
Agreement and dispersion metrics use combined values before final column
quantization.

## Example: track a satellite

Parse a two-line element set, run SGP4, and take a look angle from a ground
station. No data files and no setup: give it the elements and a station, and it
returns azimuth, elevation, and slant range.

```elixir
line1 = "1 25544U 98067A   24001.50000000  .00016717  00000-0  10270-3 0  9009"
line2 = "2 25544  51.6400 208.8657 0002644 250.3037 109.7782 15.49560812999990"
station = %{latitude: 51.5, longitude: -0.1, altitude_m: 10.0}

with {:ok, tle} <- Sidereon.parse_tle(line1, line2),
     {:ok, look} <- Sidereon.look_angle(tle, ~U[2024-01-01 12:00:00Z], station) do
  look.azimuth      # degrees
  look.elevation    # degrees
  look.range_km     # slant range
end
```

The same parsed elements feed `Sidereon.propagate/2` (TEME position and
velocity), `Sidereon.geodetic/2` (the sub-satellite point), and
`Sidereon.predict_passes/5` (every pass above a minimum elevation over a window).

## Example: solve a position

The positioning engine is the other half of the library. Feed it pseudoranges
and a precise-ephemeris product and it returns a least-squares fix with ECEF and
geodetic positions plus geometry diagnostics.

```elixir
# GPS L1 pseudoranges (meters) for the satellites in view at the epoch, computed without
# a delay of the atmosphere.
observations = [
  {"G08", 23_825_519.8},
  {"G10", 22_717_690.1},
  {"G16", 20_478_653.4},
  {"G18", 21_768_335.2},
  {"G20", 21_248_327.7},
  {"G21", 20_808_709.8}
]

# `sp3_data` is a precise SP3 ephemeris (a string, or load one with
# `Sidereon.GNSS.SP3.load/1`).
with {:ok, sp3} <- Sidereon.GNSS.SP3.parse(sp3_data),
     {:ok, solution} <-
       Sidereon.GNSS.Positioning.solve(sp3, observations, ~N[2020-06-24 12:00:00],
         ionosphere: false,
         troposphere: false,
         initial_guess: [4_500_000.0, 500_000.0, 4_500_000.0, 0.0]) do
  solution.position     # %{x_m, y_m, z_m} ITRF/IGS ECEF meters
  solution.geodetic     # %{lat_rad, lon_rad, height_m}
  solution.rx_clock_s   # receiver clock bias, seconds
  solution.dop.pdop     # position dilution of precision
  solution.used_sats    # satellites that contributed to the fix
end
```

A measured pseudorange holds the delays of the ionosphere and the troposphere, and a
solve corrects both by default. A navigation product brings the coefficients of the
ionosphere. An SP3 product has none, and the solve returns
`{:error, :missing_klobuchar_coefficients}` without them: state `:klobuchar_alpha` and
`:klobuchar_beta` from the navigation message of the day.

`Sidereon.GNSS.RTK` and the PPP and DGNSS solvers follow the same pattern:
observations and a product in, a typed solution out.

Precise-positioning preprocessing and integrity support is grouped under
`Sidereon.GNSS.PrecisePositioning`: `TEC` estimates and levels dual-frequency
TEC arcs, `CycleSlip` maintains Melbourne-Wubbena and geometry-free detector
state, `Prep` prepares float and wide-lane-fixed epochs, `RAIM` provides global
tests, Brown snapshot-RAIM fault protection levels and FDE; protection levels
require positive redundancy, while `fault_free_accuracy_bounds` returns
fault-free accuracy bounds. `Kinematic` exposes the kinematic PPP
predict/correct cycle and ordered-arc solver. Exact epochs use
`Sidereon.GNSS.Time.ExactEpoch` resources throughout, and failures are typed
structs carrying stable core variants and display text.

For post-solve integrity checks, use `Sidereon.GNSS.QC.RaimInput.new/2` with
`Sidereon.GNSS.QC.raim/2` to run residual RAIM from satellite ids and
post-fit residuals. RAIM weights must come from per-satellite residual
variances; unit weights on metre-scale residuals make `fault_detected`
saturate near 100%:

```elixir
# {satellite, elevation in degrees}
entries = [
  {"G01", 72.0},
  {"G02", 42.0},
  {"G03", 35.0},
  {"G04", 58.0},
  {"G05", 21.0},
  {"G06", 15.0}
]

# The satellites of a solution and their post-fit residuals in meters.
input =
  Sidereon.GNSS.QC.RaimInput.new(
    ["G01", "G02", "G03", "G04", "G05", "G06"],
    [0.4, -0.9, 1.1, -0.3, 1.6, -1.9]
  )

weights = Sidereon.GNSS.QC.weight_vector(entries, a: 0.8, b: 0.8)
raim = Sidereon.GNSS.QC.raim(input, weights: weights)
raim.fault_detected
```

Use `Sidereon.GNSS.ARAIM.Geometry.from_az_el_deg/3` with
`Sidereon.GNSS.ARAIM.araim/3` to compute HPL/VPL protection levels from
azimuth/elevation rows, ISM records, and an integrity allocation.

A runnable [`sidereon.livemd`](sidereon.livemd) walks through propagation,
positioning, and conjunction screening; more notebooks live under
[the examples directory](https://github.com/neilberkman/sidereon-ex/tree/main/examples).

## SP3 interpolation policy and continuity

Parsed SP3 products and their cached interpolants use RTKLIB's eleven-epoch
Neville interpolation after correcting for Earth rotation. The default spans
irregular sampling intervals when all eleven epochs have orbit data. Product
clocks interpolate linearly between adjacent records and hold the edge value
outside them. Sample-backed sources use the same interpolation when the samples
retain the contributing epochs and records. Use the parsed product or its store
to retain clock-only records and epochs without positions.
`Sidereon.GNSS.SP3.position/4` requires `extrapolate: true` to
query beyond the product span, up to 900 seconds at either end.

`Sidereon.GNSS.SP3.load/2`, `Sidereon.GNSS.SP3.parse/2`, and
`Sidereon.GNSS.SP3.parse_exact/3` accept a `:gap_threshold_factor` greater
than 1.0. For an explicit gap policy, the factor sets the multiple of nominal
node spacing above which consecutive records mark a coverage gap.

```elixir
# Parse SP3 with a relaxed gap threshold to bridge coverage gaps:
{:ok, sp3} = Sidereon.GNSS.SP3.load("path/to/ephemeris.sp3", gap_threshold_factor: 13.0)
13.0 = Sidereon.GNSS.SP3.gap_threshold_factor(sp3)
```

The configured policy propagates across the pipeline:
- Carried by parsed `Sidereon.GNSS.SP3` products and retrievable with `Sidereon.GNSS.SP3.gap_threshold_factor/1`.
- Configurable on sample sources via `Sidereon.GNSS.PreciseEphemeris.from_samples/2` and `Sidereon.GNSS.PreciseEphemeris.gap_threshold_factor/1`.
- Inherited or overridden by cached interpolants via `Sidereon.GNSS.PreciseEphemeris.Interpolant.from_sp3/2`, `from_samples/2`, and `from_precise_ephemeris_samples/2`.
- Persisted in binary store headers via `artifact_bytes/2` and restored on `open/1` via `Sidereon.GNSS.PreciseEphemeris.InterpolantArtifact` and `PreciseInterpolantArtifact`.
- Applied during continuity checks and multi-center merges with `Sidereon.GNSS.SP3.check_continuity/2`, `Sidereon.GNSS.SP3.continuity_verdict/4`, and `Sidereon.GNSS.SP3.merge/2` (supporting `:orbit_class`, explicit `:max_speed_m_s`, `:residual_tolerance_m`, and `:gap_threshold_factor` under `:verify_continuity`).

## What's in the box


- **Orbit propagation** SGP4 / SDP4 from TLE and OMM, numerical propagation
  with a composable force model (spherical-harmonic geopotential to selectable
  degree and order, Sun/Moon third-body, solar radiation pressure, relativistic
  correction, atmospheric drag), orbital decay estimation with a post-decay
  validity latch, two-body Kepler propagation, ground track,
  sub-satellite point, eclipse, Sun and Moon angles, and Doppler. See
  `Sidereon`, `Sidereon.Propagator`, `Sidereon.SGP4`, `Sidereon.Drag`.
- **GNSS positioning** single-point positioning (SPP), public multi-epoch
  static positioning with covariance, leave-one-out redundancy diagnostics,
  and robust weighting, RINEX observation to SPP assembly and solve helpers,
  RTK (float, integer-fixed, fix-and-hold) with typed arc/static/wide-lane
  configs, PPP with precomputed clock-datum `:code_bias` and station/antenna
  corrections (`Sidereon.GNSS.PPPCorrections`), temporal-correlation covariance
  using calibrated day-length bounds, optional elevation cutoff, optional
  tropospheric-gradient estimation, reference/canonical PPP auto-init strategy
  selection, and a low-level precomputed-state range-rate prediction and
  velocity least-squares entry point, with additive detailed PPP solve errors,
  DGNSS, Huber-reweighted solves, RAIM with fault detection and exclusion,
  RAIM over existing SPP solutions, SBAS and RTCM SSR / Galileo HAS corrections,
  dilution of precision, and receiver velocity from Doppler. See
  `Sidereon.GNSS.Positioning`,
  `Sidereon.GNSS.StaticPositioning`, `Sidereon.GNSS.RTK`,
  `Sidereon.GNSS.PrecisePositioning`, `Sidereon.GNSS.DGNSS`,
  `Sidereon.GNSS.QC`, `Sidereon.GNSS.SBAS`, `Sidereon.GNSS.SSR`,
  `Sidereon.GNSS.HAS`.
- **Integrity and error bounds** multi-constellation ARAIM protection levels,
  SBAS protection levels (DO-229), per-observation reliability (minimal
  detectable bias, internal and external), observability classification of
  every solution (rank, redundancy, conditioning) with standalone
  `Sidereon.GeometryQuality.classify/7` and `Thresholds`, shared 2x2
  covariance ellipses, gain-row metrics, and normal-tail special functions in
  `Sidereon.Integrity`, named kernel tolerances in `Sidereon.Tolerances`, and
  covariance-derived error metrics (CEP, R95, SEP, error ellipse) that report
  wide or flagged bounds for weak geometry rather than fabricated confidence.
  See `Sidereon.GNSS.ARAIM`, `Sidereon.Reliability`, `Sidereon.ErrorMetrics`,
  `Sidereon.GeometryQuality`, `Sidereon.Integrity`, `Sidereon.Tolerances`,
  `Sidereon.GNSS.QC`, `Sidereon.GNSS.SBAS`.
- **Timing, estimation, and geodesy** Allan-family clock stability with
  power-law noise identification (IEEE 1139), scalar Kalman and alpha-beta
  trackers with innovation gating, NIS/MAD/EWMA helpers, and CFAR thresholds,
  source localization (ToA/TDOA) of one event (`locate_source/4`) or of many events with
  one sensor array (`locate_source_batch/4`), station velocity (MIDAS) with trajectory
  fitting, step detection, and network motion fields, repeating-geometry (sidereal)
  filtering, geodesic direct and inverse problems including auxiliary arc,
  reduced length and geodesic scales (`Sidereon.geodesic_direct_detailed/4`
  and `Sidereon.geodesic_inverse_detailed/4`), general-ellipsoid geodesics and
  geodesic polygons with holes (`Sidereon.Geodesic`), an epoch-aware
  terrestrial frame catalog (ITRF/ETRF Helmert sets and ITRF2014/ITRF2020
  tectonic plate motion models in `Sidereon.FrameCatalog`), PROJ-compatible
  EGM96 GTX, NGS `.bin`, and ISG regional geoid grids with biquadratic / INTG
  interpolation and vertical datum conversions (`Sidereon.Geoid`), terrain
  horizon masks over DTED and memory-mapped terrain (`Sidereon.TerrainHorizon`),
  bounded-variable and non-negative linear least squares (`lsq_linear_bvls`,
  `nnls`), dense convex quadratic programming (`solve_dense_qp`), safeguarded
  MINPACK `lmpar` trust-region subproblems and configurable finite-difference
  steps (`Sidereon.LeastSquares`), bounded-iteration LAMBDA ILS search
  (`Sidereon.ILS`), and
  batch least-squares orbit fitting against precise ephemerides (including
  terrestrial-frame SP3) with a per-satellite residual ledger. See
  `Sidereon.ClockStability`, `Sidereon.Estimation`, `Sidereon.SourceLocalization`,
  `Sidereon.GeodeticTimeSeries`, `Sidereon.Sidereal`, `Sidereon.OrbitDetermination`,
  `Sidereon.Geodesic`, `Sidereon.Geoid`, `Sidereon.TerrainHorizon`,
  `Sidereon.LeastSquares`, `Sidereon.ILS`.
- **GNSS data and observations** SP3 (read, multi-center merge, write), broadcast
  navigation (RINEX 3.x / 4.x), GPS LNAV/CNAV broadcast ephemeris fitting
  (`Sidereon.GNSS.BroadcastFit`), prediction quality and continuity scoring
  (`Sidereon.GNSS.PredictionQuality`), satellite maneuver, clock-jump, and
  outage detection with event-free arcs and post-event broadcast seeding
  (`Sidereon.GNSS.SatelliteEvents`), IGS satellite metadata SINEX and dated
  constellation catalogs (`Sidereon.GNSS.SatMetadata`,
  `Sidereon.GNSS.Constellation`), IONEX, ANTEX, CLK, satellite code biases
  (Bias-SINEX and CODE DCB with OSB / DSB lookup), uniform satellite-state
  sampling and optional-clock reads (`Sidereon.GNSS.EphemerisSource`) that
  treat precise and broadcast sources interchangeably, serial and parallel
  multi-source batch observable and media-delay prediction
  (`Sidereon.GNSS.Observables.predict_batch/3`, `predict_with_media/5`,
  `predict_batch_with_media/3`), RTCM 3
  broadcast ephemeris decode for GPS (1019), GLONASS (1020), Galileo
  (1045/1046), BeiDou (1042), and QZSS (1044), Galileo HAS MT1 codec and SSR
  ingestion (`Sidereon.GNSS.HAS`, `Sidereon.GNSS.SSR`), each real-data validated,
  RINEX 3 observations with Hatanaka / CRINEX decoding, carrier-phase
  combinations, cycle-slip detection, Hatch smoothing, ionosphere-free
  combination, precise interpolant artifacts, NTRIP request-byte construction,
  and GPS L1 C/A signal generation, acquisition, and LNAV decode.
  See `Sidereon.GNSS.SP3`, `Sidereon.GNSS.Broadcast`,
  `Sidereon.GNSS.BroadcastFit`, `Sidereon.GNSS.Almanac`, `Sidereon.GNSS.IgsErp`,
  `Sidereon.GNSS.NMEA`, `Sidereon.GNSS.PredictionQuality`,
  `Sidereon.GNSS.SatelliteEvents`, `Sidereon.GNSS.SatMetadata`,
  `Sidereon.GNSS.Ephemeris`, `Sidereon.GNSS.EphemerisSource`,
  `Sidereon.GNSS.Observables`, `Sidereon.GNSS.Bias`, `Sidereon.GNSS.CarrierPhase`, `Sidereon.GNSS.RTCM`,
  `Sidereon.GNSS.HAS`.
- **Ephemeris and time** JPL SPK / `.bsp` kernels for Sun, Moon, and planets;
  TEME, GCRS, ITRS, geodetic, ECEF, and topocentric frames with IAU2000A
  nutation and IAU2006 precession (including `Sidereon.Coordinates.teme_to_gcrs_matrix/1`);
  caller-supplied IERS EOP and leap-second
  tables (`finals2000A.*`, `finals.*`, EOP 14/20 C04, `Leap_Second.dat`,
  `leap-seconds.list`, USNO `tai-utc.dat`) and polar-motion-series Earth
  orientation providers; frame-tagged ITRF/WGS84 values and geocentric NEU
  basis; UTC / TAI / TT / TDB / UT1 scales (including split-TT `TimeScales`,
  scale-explicit ISO 8601 / RFC 3339 parsing and formatting, GPS coordinate
  seconds/days, split MJD, and CCSDS 301.0-B-4 CDS/CUC binary time codes).
  See `Sidereon.Ephemeris`, `Sidereon.EOP`,
  `Sidereon.PolarMotionSeriesEarthOrientationProvider`, `Sidereon.Coordinates`,
  `Sidereon.Frame`, `Sidereon.GNSS.Time`, `Sidereon.GNSS.Time.Iso8601`,
  `Sidereon.GNSS.Time.GpsCoord`, `Sidereon.GNSS.Time.Ccsds`.
- **Geometry and events** pass prediction (microsecond UTC and full-precision
  `Sidereon.ExactPass` instants with `Sidereon.Passes.predict_exact/5` and
  `look_angle_at_instant/4`), look angles, eclipse seasons and
  GNSS yaw-turn seasons (`Sidereon.EclipseSeason`), conjunction and catalog
  TCA screening with TEME-to-GCRS position covariance rotation
  (`Sidereon.Conjunction.teme_to_gcrs_position_covariance/2`), collision probability (Foster equal-area and numerical), CCSDS CDM
  parsing, covariance propagation, initial orbit determination (Gibbs,
  Herrick-Gibbs, Gauss angles-only), Lambert transfers, relative motion in
  RIC / RTN / LVLH frames with Clohessy-Wiltshire propagation,
  anomaly conversions, orbital element conversions including equinoctial and
  modified equinoctial forms, and angular geometry (angular separation,
  position angle, phase angle, beta angle). See `Sidereon.Passes`,
  `Sidereon.Conjunction`, `Sidereon.Collision`, `Sidereon.IOD`, `Sidereon.Lambert`,
  `Sidereon.OrbitalElements`, `Sidereon.Astro.Relative`, `Sidereon.Astro.Anomaly`,
  `Sidereon.Astro.Equinoctial`, `Sidereon.Angles`.
- **Observation and almanac** apparent topocentric places (right ascension,
  declination, azimuth, elevation) for the Sun, Moon, and any SPK body;
  sub-solar and sub-observer points, terminator latitude, parallactic angle,
  and satellite visual magnitude; Moon rise / set, illumination, and meridian
  transits; seasons, moon phases, planetary events, and lunar / solar eclipses
  over calendar or split Julian date windows. See `Sidereon.Astro.Observe`,
  `Sidereon.Astro.Almanac`, `Sidereon.Bodies`, `Sidereon.Observation`.
- **Atmosphere** Klobuchar and Galileo NeQuick-G ionospheric delay, IONEX grids
  (including `RtklibEpoch` slant evaluation),
  tropospheric zenith delay (Saastamoinen and altitude-scaled exponential ZWD),
  mapping (Niell and VMF1), and slant delays (including `RtklibEpoch` and
  ECEF ZWD evaluation), and NRLMSISE-00 neutral density (daily Ap and
  seven-element 3-hour Ap history). See
  `Sidereon.GNSS.Ionosphere`, `Sidereon.GNSS.Troposphere`, `Sidereon.Atmosphere`.
- **RF link budget** free-space path loss, EIRP, C/N0, dish gain, and link
  margin. See `Sidereon.RF`.
- **Terrain and data acquisition** DTED terrain elevation lookup with typed
  lookup options, memory-mappable terrain stores (including direct DTED builders
  `Sidereon.Terrain.MmapTerrain.from_dted_tree/1` and `from_dted_tile_list/1`), EGM2008 raster-window geoid
  loading, and cache-first download of GNSS products (SP3, CLK, NAV, IONEX) and
  DTED tiles from public archives. Exact SP3/IONEX requests can select direct,
  NASA CDDIS/Earthdata, local-file, or in-memory sources without changing
  product identity, and return verified provenance. These requests and SP3 merges
  need Linux or macOS. See `Sidereon.Terrain`,
  `Sidereon.GNSS.Data`, and `Sidereon.GNSS.Distribution`.
- **GNSS/INS fusion** strapdown mechanization with an error-state EKF (UKF
  option), loose and tight coupling with typed measurement inputs, IGG-III loose
  updates, an RTS smoother, encoded-state restore helpers, a serializable filter
  state, and field mode: zero-velocity and zero-angular-rate updates,
  non-holonomic constraints, per-fix-status weighting, and the IMU-to-body
  mounting matrix, all off by default. Per-row and joint innovation gates are
  mutually exclusive; EKF gates belong to the loose/tight update options and
  UKF gates to `ukf_update_options`. Rejected updates coast and retain their
  covariance. See `Sidereon.GNSS.Fusion`.
- **Reference-station static solve** rover and reference observations in, one
  station coordinate with covariance and typed per-mode errors out. See
  `Sidereon.GNSS.RTK`.
- **Scenario simulation** deterministic synthetic observables plus a
  ground-truth error ledger from a versioned scenario. See `Sidereon.GNSS.Scenario`.
- **Signal analysis** closed-form BPSK/BOC spectra, spectral separation
  coefficients, DLL jitter, multipath envelopes, and typed option structs. See
  `Sidereon.GNSS.Signal.Analysis`.
- **Format parse and serialize** TLE and OMM (KVN, XML, JSON) parse and encode,
  CCSDS OPM / OEM / CDM / TDM, and the GNSS products above. See `Sidereon.Format.TLE`,
  `Sidereon.Format.OMM`, `Sidereon.CCSDS.OPM`, `Sidereon.CCSDS.OEM`, `Sidereon.CCSDS.TDM`.
  OMM KVN and XML writers require mandatory CCSDS fields; their lenient
  counterparts accept partial messages.
  `Sidereon.GNSS.Data` builds CelesTrak GP and NAVCEN URLs, parses GP
  responses with source bytes and typed rejections, and fetches and caches
  catalog data. GP cache entries are fresh for two hours by default.
  TDM also exposes ordered metadata lookup, matching read/write policies, and
  typed input-error kinds with core diagnostic text.

Every result is what the engine computes, returned as plain Elixir structs and
maps with `{:ok, _}` / `{:error, _}` tuples. Full signatures live on
[HexDocs](https://hexdocs.pm/sidereon).

## Numerical forces and orbit fits

`Sidereon.Propagator.propagate_state/3` samples an inertial Cartesian state at
absolute TDB epochs. The integrator advances in elapsed TT and evaluates
forces at each step's TDB epoch. Atmospheric drag uses UT1 Earth orientation
and UTC space-weather inputs. Select built-in gravity and perturbations with
`:forces`. Supply `:drag` for fixed space weather or add `:space_weather_table`
and, optionally, `:space_weather_policy` for table-driven drag. The
`:additional_forces` option takes the same force objects as an orbit parameter
fit and evaluates them in list order after the built-in configuration and drag.

`Sidereon.Propagator.propagate_to_with_context/3` returns the full integration
result at a single TDB epoch. It takes the same force options as
`propagate_state/3`. In `Sidereon.Propagator.IntegratorOptions`, the default
`method: :automatic` selects DP853 for adaptive state and variational
propagation and RK4 for fixed steps. To choose a method explicitly, use
`:runge_kutta_4`, `:dormand_prince_54` or `:dormand_prince_853`.
Select DP54 with `integrator: :dp54` or `method: :dormand_prince_54`.
`dense_output: true` does not change the method. With DP54 and that option,
`DenseOutput.coverage/1` gives the earliest and latest covered epochs and
`DenseOutput.eval/2` gives the GCRF state at an epoch on the arc.

`PropagationContext.with_body_fixed_frame_provider/2` accepts `:tdb` for the
built-in Earth orientation provider with strict UT1 validity, or an IERS 2010
provider for supplied daily samples. Pass `:strict` or `:permissive` as the third
argument to configure the built-in provider explicitly. An orbit parameter
fit with a configured provider requires the provider and fit to use the same
UT1 validity mode.

Pass a `:context` with a body-fixed frame provider when using tides in
`propagate_state/3` or `propagate_to_with_context/3`, whether selected in
`:forces` or supplied in `:additional_forces`. The `:de_ephemeris` option supplies
Sun and Moon positions. Standalone tide evaluation and orbit parameter fits
with tides also require a body-fixed frame provider. The relative-span
`propagate/3` uses its built-in TDB provider for tide selectors.

Select covariance forces with `:forces` on both `propagate_covariance/4` and
`propagate_covariance_with_context/5`. The `:twobody_j2` selector uses two-body
gravity with J2. The state, state-transition and covariance functions that
take a propagation context return `{:error, %Sidereon.Forces.PropagationError{}}`
for rejected force selectors and propagation failures. A covariance with
dimensions other than 6×6 has error kind `:invalid_dimensions` in the
context-based functions. The context-based decay estimators return
`{:error, %Sidereon.Drag.DecayError{}}` for invalid options and decay failures.

`Sidereon.Forces` evaluates accelerations, estimable parameters and position,
velocity and parameter partials. Its concrete force models include ECOM1,
ECOM2, empirical RTN, cannonball solar radiation pressure, and Earth albedo and
infrared radiation pressure. `CompositeForceModel` evaluates components in
the order supplied. Use a model as the variational equations' force or
supply it in `:additional_forces` for state propagation and orbit parameter
fitting in `Sidereon.OrbitDetermination.Parameters`. The position-based fit estimates
the initial state and selected force parameters, returning covariance,
correlation and post-fit residuals. `OrbitParameterFitOptions` defaults to
normalized-driver Gauss–Newton with QR and Dormand–Prince 8(5,3) (DP853),
reproducing Orekit 13.1.10 with equivalent input data and force models. The
default `max_iterations` is 40. `OrbitParameterFit.iterations` counts
Gauss–Newton steps.

Both estimators honour an explicit integration method. With `:automatic` or
`nil`, `integrator: :rk4` selects RK4 and `integrator: :dp54` Dormand–Prince
5(4) (DP54). Otherwise normalized QR uses DP853 and column-scaled uses DP54. Select the 4.2.0 algorithm
with `estimator: :column_scaled`, `integrator: :dp54`,
`integrator_options: IntegratorOptions.default()`, and `max_iterations: 25`.

To retrieve the unscaled physical formal covariance alongside the scaled fit
covariance, use
`fit_inertial_orbit_parameters_with_formal_covariance/3`,
`fit_sp3_ecef_orbit_parameters_with_formal_covariance/3`, and their
`_and_validity/4` variants, returning `%FormalOrbitParameterFit{}` with
`%FormalOrbitParameterCovariance{}`, `sigma/2`, and `correlation/3`. Its
`evaluations` field includes the seed evaluation for normalized QR and is
`nil` for column-scaled fits. Positions in the inertial fit and SP3 observations
are in metres. The fitted state uses
kilometres and kilometres per second at the first observation's TDB epoch.
Both fits return `{:error, %OrbitParameterFitError{}}` for rejected options,
with the kind, detail and diagnostic message.

For state-only precise-orbit fits in `Sidereon.OrbitDetermination`,
`OrbitFitOptions` and `OrbitFitEstimator` default to `:auto` (Orekit normalized
Gauss–Newton QR with DP853, recovering through trust region on failure). Pass
`estimator: :normalized_qr` to require QR without fallback, or
`OrbitFitOptions.trust_region/1` (or `estimator: :trust_region`) to select the
damped finite-difference solver directly with `:owned_gaussian_first_tie` or
`:nalgebra_lu`.

For reduced orbits, `Sidereon.GNSS.ReducedOrbit.fit_gcrs_trust_region/4` fits
`%ReducedOrbitElements{}` directly to inertial GCRF positions with
caller-supplied parameter scales, and `position_velocity_gcrs_at_offset/3`
evaluates the elements directly in metres and metres per second. Both take
the reference epoch's `:time_scale` explicitly. Default single-point solves use
RTKLIB demo5 `estpos` iteration (with `satposs` placement for broadcast
ephemerides), while robust SPP, multi-epoch static positioning, reduced-orbit
fits and source localization use the dense trust-region reflective iteration of
SciPy's `least_squares` with Reference BLAS/LAPACK 3.12.1. The step inside the
trust region is that of MINPACK's `lmpar` by default. State `subproblem: :scipy`
for SciPy's step in `Sidereon.LeastSquares`, `Sidereon.SGP4.fit_tle/2`,
`Sidereon.GNSS.StaticPositioning.solve/3`,
`Sidereon.GNSS.BroadcastFit.fit_broadcast_ephemeris/4`,
`Sidereon.GeodeticTimeSeries.fit_trajectory/3`,
`Sidereon.SourceLocalization.locate_source/4` and `locate_source_batch/4`. The
minimum is the same and the last digits differ. Robust SPP and the reduced-orbit
fits have no option for it.

Solar radiation pressure uses the apparent discs of the WGS84 oblate Earth
and the Moon by default, with flux based on satellite–Sun distance. Construct
with separate cross-section, mass, pressure, and reference distance via
`SolarRadiationPressure.with_pressure_and_spacecraft/5` and evaluate SI
acceleration with Orekit eclipse masking via
`acceleration_with_orekit_eclipse_m/4`. Set `with_shadow_function/2`,
`with_earth_shadow_model/2` and `with_moon_eclipse/2` to choose its occultation
geometry. Earth radiation pressure offers lunar occultation as an option.

`Sidereon.Forces.IcgemGravityField` reads ICGEM coefficients, uncertainties,
tide conventions and time-variable terms. Its spherical-harmonic models
evaluate body-fixed acceleration and potential through Holmes–Featherstone
recursion, including degree-2+ SI evaluation via
`SphericalHarmonicGravity.body_fixed_perturbation_at_si/3`. Time-variable
coefficients take TT seconds past J2000.

## Analytic orbits and celestial geometry

`Sidereon.Propagator.Analytic` provides the Eckstein–Hechler and
Brouwer–Lyddane theories, Cartesian and orbital element conversions, and
mean and osculating states, including Orekit Brouwer–Lyddane periodic terms via
`BrouwerLyddanePropagator.new_with_orekit_terms/4`,
`from_mean_elements_with_orekit_terms/4`,
`brouwer_lyddane_mean_elements_with_orekit_terms/3`, and
`brouwer_lyddane_osculating_elements_with_orekit_terms/2`. Analytic angles are
in radians and epochs are TDB seconds past J2000.

`Sidereon.DeEphemeris` reads JPL DE binary files and returns geocentric
GCRF Sun and Moon states in metres and metres per second.
`Sidereon.Ephemeris` evaluates JPL/NAIF SPK kernels across segment types 1, 2,
3, 5, 8, 9, 12–15, 17–19, and 21 in both little-endian and big-endian DAF byte
orders, returning `{:error, {:non_inertial_frame_rotation, from, to}}` for
unknown or non-inertial segment frames.
`Sidereon.Astro.BodyFrames` provides solar-system body-fixed frames and surface
geometry: IAU WGCCRE 2015 rotational models for 61 bodies, NAIF binary PCK
(`DAF/PCK` Types 2, 3, and 20) and `BinaryPckKernels` pools, lunar Principal-Axis
(PA) and Mean-Earth/Polar-Axis (ME) frames for DE421 and DE440, spherical/oblate/triaxial
`BodyEllipsoid` geometry, planetocentric and planetographic coordinates with
East/West longitude sense, sub-observer points, surface illumination angles, and
frame-tagged surface observations (`observe_from_body_surface/4`).
`Sidereon.Bodies` also provides analytic GCRS positions. Use
`Sidereon.Iers2010EarthOrientationProvider` with daily Earth orientation
samples to evaluate GCRF–ITRF rotations, rotation rates and quaternions.
Use `orientation_handle_at_utc_mjd/3` or `orientation_handle_at_tdb_seconds/2`
with `EarthOrientationHandle.itrf_to_gcrf_position_m/2` to rotate terrestrial
positions directly in metres. `Sidereon.Iau2006Rotation` computes separate GCRS-to-CIRS
and CIRS-to-ITRS matrices from split TT and UT1 Julian dates or bracketing
IERS UTC samples. `Sidereon.Coordinates` also exposes mean-of-date vector
rotations (`gcrs_to_mean_of_date_vector/2`, `mean_of_date_to_gcrs_vector/2`)
and Skyfield topocentric geometry (`itrs_to_topocentric_skyfield/2`).
A `Sidereon.Propagator.PropagationContext` can supply both Earth orientation
and JPL DE positions to propagation and force evaluation.

`Sidereon.Eclipse` provides lunar and combined Earth–Moon occultation alongside
the conical Earth shadow model, as well as SI Orekit lighting ratios and shadow
fractions (`orekit_earth_lighting_ratio_m/3`, `orekit_moon_lighting_ratio_m/3`,
`orekit_earth_moon_lighting_ratio_m/4`,
`orekit_earth_moon_shadow_fraction_m/4`). Gradient calls return position
derivatives per kilometre. `Sidereon.GNSS.Attitude` identifies GNSS spacecraft
blocks, returns their published yaw-law parameters (including
`GnssAttitudeLaw.galileo_iov_yaw_rate/1`), and evaluates nominal yaw and
Sun-fixed DYB axes from geocentric inertial vectors in SI units.

Use `Sidereon.GNSS.Attitude.gnss_attitude/3`,
`gnss_attitude_with_turn_timing/4` (with `TurnTiming` `:geometric` or
`:orekit_single_epoch`, returning `%GnssAttitudeEvaluation{}`), or the batch
entry points `gnss_attitude_batch/3` and
`gnss_attitude_batch_with_turn_timing/4` to evaluate a yaw law along an
`OrbitAttitudeTrajectory` at TDB seconds past J2000. For cached geometric turn
reuse across calls or epochs, use `GnssAttitudeProvider` (`new/1`, `law/1`,
`clear_cache/1`, `attitude/3`, `evaluation/3`, `attitude_batch/3`,
`evaluation_batch/3`); for sequential Orekit turn caching across epochs, use
`OrekitGnssAttitudeProvider` (`new/1`, `attitude/3`, `attitude_batch/3`). Build the
trajectory from SP3, broadcast navigation, an orbit scoring source, a GCRF
analytic orbit or continuous numerical output. Earth-fixed sources support the
default TDB orientation provider and the IERS 2010 provider. Pass `:tdb` to use
core's default UT1 policy, or `{:tdb, :strict}` or `{:tdb, :permissive}` to
select it explicitly. Use `with_velocity_half_step_s/2` to set the differencing
interval for Earth-fixed velocities. `sample/2` returns the satellite and Sun in
GCRF in metres and metres per second. The Sun comes from the analytic ephemeris
by default. Use `with_de_ephemeris/2` to supply a JPL DE ephemeris.

For continuous numerical output, set `dense_output: true` on
`Sidereon.Propagator.IntegratorOptions` and pass it under `:integration` to
`Sidereon.Propagator.propagate_to_with_context/3` with DP5(4). Pass the
result's `dense` field to `OrbitAttitudeTrajectory.from_dense_output/1`.
The requested epoch and any neighbouring epochs needed by the yaw law must
lie within the available coverage.

## Orbit scoring

`Sidereon.OrbitScoring` compares a predicted SP3 product, broadcast ephemeris
or sampled trajectory against a precise SP3 reference. With the default
`:inertial` triad, `score_orbit/4` uses a Hermite SP3 reference interpolant
through up to 11 records and an IERS 2010 GCRF transformation with zero daily
EOP corrections and direct subdaily tidal corrections. Call
`score_orbit_with_earth_orientation/5` with a
`Sidereon.Iers2010EarthOrientationProvider` to supply daily Earth orientation
for the inertial triad. Use `score_orbit_with_hermite_reference/4` to choose
Hermite interpolation with an `:earth_fixed` triad.
UTC prediction horizons use elapsed SI seconds when the orbit source supplies
its UTC prediction origin.
`tnw_components/3` resolves position differences onto tangential, normal, and
out-of-plane axes alongside `rtn_components/3`. The report gives radial,
transverse and normal errors, clock errors and SISRE by satellite,
constellation and prediction horizon. Coverage counts account for each
requested satellite and epoch. Callers can choose the evaluation epochs,
clock datum, RTN velocity convention, SISRE weights and frame reconciliation.
Invalid inputs and orientation failures are reported as `OrbitScoreError`
values (including `:earth_orientation`) with the refusal details.

## RTKLIB-exact positioning, ARAIM variants, and chi-square quantiles

- **RTKLIB-exact entry points:** `Sidereon.GNSS.Positioning.solve_rtklib/4`
  runs RTKLIB's single-frequency broadcast SPP estimator with
  `RtklibSppOptions`, `RtklibFaultExclusion` (`:off`, `:on_failure`, `:always`),
  `RtklibSppSolution`, and typed `RtklibSppError` (`:invalid_input`,
  `:singular`, `:iteration_limit`, `:gdop`, `:missing_group_delay`).
  `Sidereon.GNSS.Broadcast` also reads, builds, validates, evaluates, and writes
  RINEX 4 BeiDou-3 civilian CNAV (`CNV1`, `CNV2`, `CNV3`) and NavIC L1 (`L1NV`)
  ephemerides (`ModernBroadcastRecord`, `BeidouCnavFields`, `NavicL1Fields`,
  `parse_rinex_modern_records/1`, `encode_rinex_modern_nav/1,2`,
  `with_message_preference/2`, `extend_modern_records/2`,
  `select_modern_record_at/3`, `select_modern_by_issue_at/5`) and applies
  code-specific BeiDou (`:b1c_data`, `:b1c_pilot`, `:b2a_data`, `:b2a_pilot`,
  `:b2b_i`) and NavIC L1/L5 group delays across positioning solvers. `Sidereon.GNSS.Time.RtklibEpoch`
  preserves whole and fractional seconds for `Sidereon.GNSS.SP3.position_rtklib/3`
  and `transmit_state_rtklib/4`. `Sidereon.GNSS.Geometry.azimuth_elevation_rtklib/2`,
  `dop_rtklib/2`, and `Sidereon.ocean_tide_loading_rtklib/7` expose RTKLIB's
  topocentric angles, DOP, and HARDISP ocean tide loading. Use
  `Sidereon.GNSS.Geometry.try_azimuth_elevation_rtklib/2` to receive a tagged
  error for undefined angles and `try_dop_rtklib/2` for undefined DOP.
  `Sidereon.ocean_tide_loading/7` uses HARDISP by default.
  `Sidereon.ocean_tide_loading_arg2/7` selects the 11-constituent IERS model.
- **Positioning filters:** `Sidereon.GNSS.PrecisePositioning.ppp_filter_update/5`
  updates a float state and full covariance from linearized measurements.
  `Sidereon.GNSS.RTK.RtklibRelpos` carries a static or kinematic baseline
  between epochs. `update/2` returns a new filter, and `status/1`, `ratio/1`
  and `position_ecef_m/1` read its solution.
- **Galileo ionosphere and RTCM:** RINEX and RTCM MSM assembly
  (`Sidereon.GNSS.SPP.spp_inputs_from_rinex_obs/3` and
  `spp_inputs_from_rtcm_msm/4`) and broadcast solves use GPS Klobuchar for
  Galileo by default. Set `galileo_ionosphere: :nequick_g` during both assembly
  and solving to use the GAL coefficients in effect at reception. This applies
  to SBAS broadcast fixes too. A precise SP3 fix uses the same Klobuchar inputs
  whether selected directly or through fallback. NeQuick-G is evaluated exactly;
  `nequick_g_arithmetic: :fast` uses double arithmetic, which takes about a
  fifth of the time. Assembled inputs do not carry the arithmetic: state it again
  in the call that solves them.
  `Sidereon.GNSS.RTCM.to_broadcast_record/2` uses the reception epoch to
  resolve a GLONASS RTCM 1020 message into a broadcast state-vector record.
- **Time scales, RINEX receive epochs and split-epoch velocities:**
  `query_time_scale` on `Sidereon.GNSS.SP3`, `Broadcast`, `SSR`, `SBAS`,
  `PreciseEphemeris.Interpolant`, and `Staleness.Sp3Selection` reports the
  scale an ephemeris source is queried in; `Sidereon.GNSS.SPP.rinex_spp_receive_time_scale/1`
  reports the receive scale RINEX assembly uses, and invalid receive epochs
  return `{:error, {:undefined_receive_time, epoch_index, observation_scale, target_scale}}`.
  Split-epoch transmission velocities are available via
  `velocity_selected_at_epoch_query` on `SP3`, `Broadcast`, `SSR`, `SBAS`, and
  `PreciseEphemeris.Interpolant`, plus `Broadcast.record_velocity_at_epoch_query/5`
  with optional GPS `:iode`.
- **UTC and TAI:** `Sidereon.try_find_leap_seconds/1` checks UTC coverage.
  `Sidereon.utc_to_tai_jd/1` and `Sidereon.tai_to_utc_jd/1` preserve the
  order of two-part Julian dates across leap seconds. For UTC products,
  `Sidereon.GNSS.SP3.position/4` accepts leap labels such as
  `{{2016, 12, 31}, {23, 59, 60.25}}`. Scalar state and range requests use
  seconds since J2000 in the source time scale. Use
  `SP3.civil_epochs_j2000_seconds/1` with `epoch_grid: :sp3_civil` to query
  SP3 batches on a grid that accounts for UTC and GLO leap seconds.
- **ARAIM and chi-square:** `Sidereon.GNSS.ARAIM.araim_with_algorithm/4` and
  `araim_detailed/4` select `:conservative` (the two-pass EU-US Working Group C
  Reference ADD v3.1 MHSS algorithm used by `araim/3`, with the caller's maximum
  fault order), `:maast_automatic` (the same two-pass ADD v3.1 algorithm with
  automatic maximum fault order derived from event probabilities and the
  unmonitored-risk threshold per Milestone 3 Annex A), or `:add_first_pass`
  (single-pass ADD v3.1 / v3.0).
  `araim_detailed/4` returns `%AraimDetailedResult{}` with per-mode `FaultModeStatus`
  dispositions (`:monitored`, `:unmonitorable`, `:removed_in_allocation`).
  `Sidereon.GNSS.QC.chi2_inv_accurate/2`, `chi2_isf_accurate/2`,
  `chi2_inv_cephes/2`, and `chi2_isf_cephes/2` expose the compensated
  extreme-tail and Cephes chi-square quantile routines directly.

```elixir
alias Sidereon.GNSS.RTK.{RelposOptions, RtklibRelpos}

# Static baseline. Each update returns a new filter value.
options = %{
  RelposOptions.default()
  | mode: :static,
    dynamics: false,
    glonass_ambiguity_mode: :off,
    base_ecef_m: base_ecef_m
}

{:ok, filter} = RtklibRelpos.new(options)

filter =
  Enum.reduce(epochs, filter, fn epoch, filter ->
    {:ok, filter, _rover_fix_ok?} = RtklibRelpos.update(filter, epoch)
    filter
  end)

RtklibRelpos.status(filter)           # :fixed, :float, ...
RtklibRelpos.position_ecef_m(filter)  # rover ECEF in metres

# TAI − UTC, and a two-part UTC Julian date carried to TAI and back.
{:ok, 37.0} = Sidereon.try_find_leap_seconds(2_460_000.5)
{:ok, tai} = Sidereon.utc_to_tai_jd({2_460_000.5, 0.25})
{:ok, {_day, _fraction}} = Sidereon.tai_to_utc_jd(tai)
```

## Other languages

sidereon is one validated engine with first-class interfaces in several
languages: Rust ([sidereon](https://github.com/neilberkman/sidereon)), Python
([sidereon-python](https://github.com/neilberkman/sidereon-python)), C
([sidereon-c](https://github.com/neilberkman/sidereon-c)), Go
([sidereon-go](https://github.com/neilberkman/sidereon-go)), Elixir (this
package), and WebAssembly
([sidereon-wasm](https://github.com/neilberkman/sidereon-wasm)). The same numbers
come out everywhere. See the live demo and docs at
[sidereon.dev](https://sidereon.dev).

## License

MIT. The engine's SGP4 propagation is a port of David Vallado's reference
implementation (credit: David Vallado, AIAA 2006); see the core
[sidereon](https://github.com/neilberkman/sidereon) crate for full attribution.

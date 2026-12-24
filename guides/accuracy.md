# Accuracy & Validation

Sidereon validates against established reference implementations at every
layer. Here is exactly what is tested, to what precision, and against
what oracle.

## Committed Oracle Fixtures

The normal test suite does **not** import Python packages at runtime. It checks
Sidereon against committed oracle fixtures: JSON / hex-float vectors generated from
pinned reference environments (Skyfield, scipy, numpy, gnssanalysis, georinex,
Astropy, Orekit, and python-sgp4, depending on the surface under
test). This makes CI deterministic and prevents package-index, BLAS, ephemeris
download, or platform-libm changes from moving the release gate.

The fixture files record their generator provenance and package versions. A
future live-oracle audit should regenerate those fixtures from the pinned Python
environment and fail on any `git diff`; that is a separate release-audit task,
not what `mix test` does today.

The `:skyfield_parity` test tag specifically selects the committed Skyfield
coordinate-oracle tests. Run `mix test --only skyfield_parity`; the regular
committed-fixture oracle tests remain part of the normal suite.

## Coordinate Transform Oracle Fixtures

The rotation stages of the TEME→GCRS→ITRS pipeline are validated against
pinned [Skyfield 1.49](https://rhodesmill.org/skyfield/) vectors with
**IEEE 754 bit-identical output** (0 ULP, zero Units in the Last Place)
on all tested platforms.
The derived geodetic and topocentric outputs are validated against
pinned Skyfield 1.49 vectors to tight numerical tolerances, but are
**not** bit-exact today.

| Transform   | Reference     | Precision                              | Verified in CI |
| ----------- | ------------- | -------------------------------------- | -------------- |
| TEME→GCRS   | Skyfield 1.49 | 0 ULP (hex-float refs, pos+vel)        | Yes            |
| GCRS→ITRS   | Skyfield 1.49 | 0 ULP (hex-float refs, isolated input) | Yes            |
| Geodetic    | Skyfield 1.49 | tolerance: 1e-8° lat/lon, 1e-9 km alt  | Yes            |
| Topocentric | Skyfield 1.49 | tolerance: 1e-6° az/el, 1 mm range     | Yes            |

The 0-ULP rows assert IEEE-754 ULP distance against hex-captured pinned
Skyfield 1.49 values. The geodetic and topocentric rows assert
`assert_in_delta` against decimal pinned Skyfield 1.49 references at the
tolerances shown (`oracle_test.exs`); they are tolerance-tested, not
bit-exact.

The transform includes IAU2000A nutation (1365 terms), IAU2006
precession, frame bias, and precise time scale conversions
(UTC→TAI→TT→TDB→UT1). The FMA discipline in `mat3_vec3_mul` matches
numpy's vectorized behavior.

**Test tag:** `:skyfield_parity`, run with `mix test --only skyfield_parity`.
All four rows above are tagged `:skyfield_parity`, and CI runs
`mix test --only skyfield_parity`
(see `.github/workflows/ci.yml`), so all four are exercised on every
push and pull request. This tag name should not be read as "all Sidereon oracle
tests use Skyfield"; most GNSS and application-level oracle fixtures are
generated from scipy/numpy/gnssanalysis/georinex/Astropy recipes instead.

## SGP4 Propagation Oracle Fixture

SGP4 propagation uses Sidereon's pure-Rust port of `python-sgp4` / David
Vallado's C++ SGP4 implementation. The core's committed SGP4 verification corpus
covers 33 satellites and 198 propagation points (1,098 position/velocity
component checks), all at 0 ULP against hex-captured outputs from that SGP4
reference.
The Elixir surface also retains an end-to-end ISS propagation check against a
pinned Skyfield 1.49 vector at the documented sub-millimetre tolerance.

## Initial Orbits, Lambert, and Element Conversions

Gibbs initial orbit determination (Gibbs 1889), Herrick-Gibbs (Herrick 1971),
Gauss angles-only IOD (Gauss 1809), Lambert transfers (Lancaster and Blanchard
1969, Izzo 2015), and the two-body anomaly, classical, equinoctial, and modified
equinoctial element conversions return the exact values of the published equations
for the given inputs, rounded once to the nearest double.

| Method                 | Published Formulation | Test Check                     |
| ---------------------- | --------------------- | ------------------------------ |
| Gibbs                  | Gibbs (1889)          | core golden + velocity check   |
| Herrick-Gibbs          | Herrick (1971)        | core golden + velocity check   |
| Gauss angles-only      | Gauss (1809)          | core golden + 1e-12 relative   |
| Lambert                | Lancaster-Blanchard   | core golden + 1e-12 relative   |
| Two-body elements      | Classical Keplerian   | core golden + invertibility    |

## Conjunction Assessment

Validated against the Iridium 33 / Cosmos 2251 collision of 2009-02-10:

- **Time of closest approach:** within ~1 hour of the known collision time (`conjunction_test.exs` asserts `tca_hours` within 1.0 of 22.1)
- **Miss distance:** under 10 km (event-level sanity check, `min_dist < 10.0` km; consistent with SGP4/TLE accuracy limits, not a precise-value oracle)

## RF Primitives

FSPL uses the standard inverse square law formula:

    FSPL = 32.45 + 20·log₁₀(f_MHz) + 20·log₁₀(d_km)

These are tolerance-only checks with **no committed oracle or golden
vector**. `fspl/2` asserts `assert_in_delta 0.01` dB against hand-computed
numbers written in test comments (`rf_test.exs`); `eirp/2` asserts exact
equality on trivial dB arithmetic; the remaining RF functions (C/N₀, link
margin, wavelength, dish gain) assert only sign and monotonicity. All RF
math is textbook dB arithmetic, but it is not cross-validated against an
external reference implementation.

## JPL Ephemeris Oracle Fixtures

The SPK/BSP reader's Mars and Venus Earth-relative positions are
validated against pinned Skyfield 1.49 vectors at **0 ULP only**
(6 components, `max_ulp = 0` against pinned Skyfield 1.49 values in
`oracle_test.exs`; the references are stored as decimal literals). Sun,
Moon, and Earth positions are covered only by
distance-magnitude **sanity bounds** (within ~20,000 km of the expected
lunar distance / 0.02 AU of 1 AU in `ephemeris_test.exs`); they are
**not** 0-ULP verified.

**Test tag:** `:spk_file`, requires `de421.bsp`, named by `SIDEREON_DE421_BSP` or in the working directory.

**Not verified in CI.** CI runs `mix test --only skyfield_parity`, so the
Mars/Venus 0-ULP test is **excluded** from CI.
The `de421.bsp` fixture it depends on is not committed to the repository,
so the only way to exercise this row is locally with the file present:
`SIDEREON_DE421_BSP=path/to/de421.bsp mix test --include spk_file`.

## What Is NOT Validated

- **Atmospheric density (NRLMSISE-00):** Evaluated from the NRLMSISE-00
  empirical atmosphere formulation (Picone, Hedin, Drob, and Aikin, *J. Geophys.
  Res.*, 2002; Hedin, *J. Geophys. Res.*, 1987; NRL `nrlmsise00_sub.for`). The
  Elixir tests verify physical ranges, altitude monotonicity, solar/geomagnetic
  sensitivity, and domain bounds rather than a separate external fixture.

- **Pass prediction timing:** Uses the full topocentric pipeline for
  elevation. The default search refines rise and set to 0.5 s and can miss a dip
  below the mask, or a pass, of at most 0.5 s. With a positive
  `time_tolerance_seconds`, those between two samples of the scan are missed; a
  smaller `step_seconds` finds them.

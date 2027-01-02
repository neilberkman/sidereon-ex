# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [4.19.0] - 2027-01-02

### Changed

- The engine dependencies are `sidereon` 4.19.0, `sidereon-core` 4.19.0 and
  `trust-region-least-squares` 0.16.1.
- Compared with 4.18.0, the precompiled arm64 NIF shrinks from 37.8 to
  34.8 MB on Linux with glibc and from 37.9 to 35.0 MB on macOS. Downloads
  remain about 16 MB on both platforms.
- The README and the data acquisition guide state that exact SP3 and IONEX downloads
  and SP3 merges need Linux or macOS. On Windows they return a `:cache_write_failed` error, as before.

## [4.18.0] - 2026-12-31

### Changed

- The engine dependencies are `sidereon` 4.18.0, `sidereon-core` 4.18.0 and
  `trust-region-least-squares` 0.16.1.
- On arm64, precompiled NIF downloads fall from 18.69 to 16.43 MB on Linux with glibc,
  from 17.39 to 16.02 MB on macOS and from about 18.7 to 16.4 MB on Linux with musl.
  On x86-64, downloads fall from about 19.9 to 18.4 MB on Linux with glibc, from about
  19.3 to 18.0 MB on macOS and from about 20.5 to 18.5 MB on Linux with musl.
  Windows and portable Linux downloads are unchanged. With the smaller files, operating
  system crash reports no longer name internal native functions. Elixir errors and stack
  traces are unchanged, including those from native panics.
- `Sidereon.GNSS.SBAS.DegradationParams.new/1` without options is the case in which the
  degradation parameters are not applied: `:eps_fc_m` is 8, where it was 0. ICAO Annex 10
  (Volume I, Appendix B, 3.5.5.6.2) adds 8 m to the UDRE sigma for a receiver that applies
  SBAS corrections without these parameters, so the former default was too small for
  everybody who did not compute the terms. An option left out has this default too.
  Default protection levels get larger: for UDREI 5 `Sidereon.GNSS.SBAS.sigma_flt_m/2`
  gives 8.91 m, where it gave 0.91 m. If you know that your terms are zero, pass
  `DegradationParams.none()`, which keeps the former numbers. If you compute the terms,
  set all of them, `:eps_fc_m` too: left out it is 8, also with `:rss_udre` true.
- `Sidereon.GNSS.SBAS.sigma_flt_m/2` and `Sidereon.GNSS.SBAS.SbasErrorModel.from_store/6`
  return `{:error, {:invalid_field, :degradation}}` for invalid terms: `:delta_udre` has
  to be positive, the other terms non-negative, all finite. `sigma_flt_m/2` returned
  `nil`, as for a satellite that is not monitored, and `from_store/6` `{:error,
  :invalid_error_model}`. `nil` is left for a UDREI without a variance, 14 and 15. A sigma
  beyond the range of a double returns `{:error, :numerical_failure}`.
- The degradation can be left out in `Sidereon.GNSS.SBAS.sigma_flt_m/1` and
  `Sidereon.GNSS.SBAS.SbasErrorModel.from_store/5` and is then `DegradationParams.new/0`.
- The delays and variances of `Sidereon.GNSS.SBAS.IonoGrid` and position solves with such
  a grid take less time.

### Fixed

- `Sidereon.GNSS.SBAS.sigma_flt_m/2` (4.16.0 and 4.17.0) and
  `Sidereon.GNSS.SBAS.SbasErrorModel.from_store/6` (0.15.0 to 4.17.0) combine the
  degradation terms as RTCA DO-229 and ICAO Annex 10 do. With the values of
  `DegradationParams.none/0` these sums do not change.
  - With `:rss_udre` false `:eps_fc_m`, `:eps_rrc_m`, `:eps_ltc_m` and `:eps_er_m` are
    added to the UDRE sigma. Their sum was combined with it as a root sum square, and the
    sigma was too small: 1.35 m instead of 1.91 m for UDREI 5 and one term of 1 m.
  - `:delta_udre` multiplies the UDRE sigma, with `:rss_udre` false and true. It
    multiplied the variance. If you passed the square of the broadcast factor, pass the
    factor itself now.
  - `:eps_iono_m` is added to the GIVE sigma of each grid point, before the interpolation
    and the obliquity factor. It was added after both, which is too small by up to the
    obliquity factor where the message has `RSS_iono` 0. Where it has `RSS_iono` 1, the
    old sigma could be too small or too large, and the new one is an upper bound.
- `Sidereon.GNSS.SBAS.sigma_flt_m/2` gives every sigma within the range of a double. It
  was `nil` where the square of a term is beyond that range, as for `:eps_fc_m` 1e200.
- `SbasErrorModel.from_store/6` multiplies the ionospheric sigma of GLONASS satellites by
  1.0384, the squared ratio of the highest GLONASS L1 carrier to that of GPS. It was up to
  3.8 % too small. Pierce point and obliquity factor are those at the height of the
  receiver, no longer those on the ground. A receiver at or above the ionospheric shell,
  350 km, is refused.
- `slant_delay_m/5`, `variance_at_ipp/3` and the `slant_variance` functions of
  `Sidereon.GNSS.SBAS.IonoGrid` and `SbasErrorModel.from_store/6` take the same grid
  points, those that ICAO Annex 10 (3.5.5.5.4) and DO-229 select from the IGP mask. The
  delays followed RTKLIB since 4.4.0, and the error model and `IonoGrid.variance_at_ipp/3`
  took the nearest points with a delay, whatever their distance, and with three points
  extrapolated outside their triangle, so a sigma could be too small. Position solves with
  an SBAS ionosphere grid change with them.
  - Between 55 and 85 degrees of latitude the corrections can change, by metres.
  - Between 75 and 85 degrees they are interpolated from two points at 75 and two at 85
    degrees, each pair to the longitude of the pierce point. There are corrections beyond
    85 degrees, up to 55 degrees from a cell of 10 by 10 degrees where there is none of 5
    by 5, and in the cells across 180 degrees of longitude.
  - There is no delay and no variance, and the error model is refused with `{:error,
    :invalid_error_model}`, where a selected point is "do not use" or had no delay so far,
    where a selected point is not monitored and the other three cannot be used, where the
    mask has only three points of the cell, the pierce point is outside their triangle and
    no cell of 10 by 10 degrees holds it, and where only a larger cell holds the pierce
    point. There is no variance, and the error model is refused, where a point that is
    used has no valid GIVE variance. Position solves leave such a satellite out with the
    reason `:sbas_iono_uncovered`.
  - Where the same points up to 75 degrees, four or three, are selected as before with the
    same entries, delays and variances are the same to the last bit. A point that two
    bands have is read from its latest entry; it was read from the lower band.
  - For `IonoGrid.new/3` the points given are the mask. Points whose coordinates are not
    multiples of 5 degrees are not selected any more.
- `Sidereon.GNSS.Attitude.dyb_axes/2` and `:dyb` of the attitudes are orthonormal for
  every direction of the Sun. With the Sun nearly along the radial direction the Y axis
  was not perpendicular to D: by up to 1e-13 where the Sun was 1e-3 rad off, more the
  closer it was, and by any amount below 1e-15 rad. Below 1e-3 rad the Y axis moves by
  about 1e-16 divided by the angle in radians. For very short and very long vectors the
  axes were not unit vectors.
- `dyb_axes/2` and the attitudes have these axes for every Sun that is not exactly along
  the radial direction. Where the product of the unit vectors rounded to zero,
  `dyb_axes/2` returned an error for such a Sun, and `:dyb` was `nil`. `dyb_axes/2` also
  refused nonzero vectors shorter than about 1e-162 m.
- `nominal_yaw/3`, `gnss_attitude/3`, `gnss_attitude_with_turn_timing/4`, their batch
  forms and the attitude providers of `Sidereon.GNSS.Attitude` give orthonormal body axes
  for a velocity nearly parallel to the position. They were off by up to about 1e-8, and
  by up to about 1e-7 with the Sun exactly radial and an angle of 1e-8 rad. For such a Sun
  the yaw, which is undefined there and decided by rounding, can change. Orbits, whose
  velocity is never that close to radial, keep their results.
- `Sidereon.Tides.station_displacement/3` and its variants return `{:error,
  {:station_tide, fields}}` with the field `"displacement"` for a displacement beyond the
  range of a double. They returned `{:error, {:invalid_argument, name}}` with the name of
  the function, for a whole batch, where now only the row has the error.
- `Sidereon.GNSS.Geometry.dop_rtklib/2` gives zero for every DOP where one is beyond the
  range of a double, as for other geometries without a DOP. Some were infinite, and the
  call raised `ArgumentError`, for satellites all within about 1e-308 rad of the horizon
  and for azimuths equal to within about 1e-313 rad. `try_dop_rtklib/2` refused these
  geometries before.
- `Sidereon.Reliability.reliability_design/2` and `reliability_araim/3` give finite
  numbers or an error. With a noncentrality near the end of the range of a double the
  bias, the bias-to-noise ratio and the external effect were infinite, and the calls
  returned `{:error, {:invalid_argument, name}}` with the name of the function. Results
  within the range are given now, and others are refused with `{:error,
  :invalid_reliability_parameter}`, and `reliability_araim/3` with `{:error,
  :invalid_allocation}`.
- `Sidereon.GNSS.ARAIM.SatelliteIsmModel.add_v3_0/6` refuses range errors and a bias
  outside [0, 1e30] m and a probability that is neither 0 nor in [1e-100, 1) with
  `{:error, :invalid_ism}`. It gave a model with these values, and `{:error,
  :numerical_failure}` for a range error above about 1e154 m.
  `Sidereon.GNSS.ARAIM.araim/3` refused such a model, but `reliability_araim/3` took one
  with an invalid bias or probability.

## [4.17.0] - 2026-12-30

### Added

- `Sidereon.SourceLocalization.locate_source_batch/4` locates many events with one sensor
  array, on several threads unless `parallel: false` is stated. `arrival_times_s` has one
  list of times per event. Each row is the result of `locate_source/4` for its event, bit
  for bit, in the order of the events. An event that cannot be solved has its error in its
  own row.

### Changed

- The engine dependencies are `sidereon` 4.17.0, `sidereon-core` 4.17.0 and
  `trust-region-least-squares` 0.16.0.
- `locate_source/4`, `source_dop/3` and `source_crlb/4` of `Sidereon.SourceLocalization` take
  less time, with the same results to the last bit.

### Fixed

- An integer that the engine holds in 8 or 16 bits is refused when it does not fit. It was
  cut to its low bits, so that 256 arrived as 0 and 65536 + 2101 as 2101.
  Numbers in range give the same results as before. The functions and what they return now:
  - `Sidereon.GNSS.Ntrip.request_bytes/2`, `ntrip_request_bytes/2`, `sourcetable/2` and
    `Sidereon.GNSS.Ntrip.Stream.start_link/1` return `{:error, {:invalid_option, :port}}` for
    a `:port` that is no integer from 1 to 65535, also with `:transport_fun` or
    `:http_client`, and `Sidereon.GNSS.Ntrip.stream/1` raises `ArgumentError`. The port 0 was
    taken before.
  - `Sidereon.GNSS.Ntrip.format_gga/2` returns `{:error, {:invalid_input, field}}` for a
    `:fix_quality` or a `:num_satellites` outside 0 to 255. A stream with such a position
    stops with `{:protocol, {:invalid_input, field}}`.
  - An `:http_client` that answers with a status outside 0 to 65535 gives
    `{:error, {:network, {:bad_http_response, answer}}}`.
  - The functions of `Sidereon.OrbitDetermination` that fit a satellite and
    `Sidereon.Sidereal.orbit_repeat_lag/3` return `{:error, {:bad_sat_id, id}}` for an id
    without a PRN from 0 to 255. `"G257"` and `{:gps, 257}` were G01, and a text without a
    number raised.
  - `Sidereon.GNSS.SP3.ExactRequest.new/4` returns `{:error, :invalid_date}`,
    `Sidereon.SpaceWeather.day/2` raises `ArgumentError` and `Sidereon.Ephemeris.position/4`
    returns `{:error, {:invalid_datetime, datetime}}` for a `Date` or a `NaiveDateTime` that
    was changed to numbers that are no date. The month 257 was January.
  - `Sidereon.GNSS.Attitude.GnssAttitudeLaw.for_block/2` returns a `GnssAttitudeError` of the
    kind `:invalid_parameter` for a PRN outside 0 to 255, and
    `Sidereon.GNSS.Attitude.gps_iia_default_yaw_rate_rad_s/1` raises `ArgumentError`.
  - `parse_truncated/3`, `gravity/3`, `gravity_in_tide_system/4` and `coefficient_at/4` of
    `Sidereon.Forces.IcgemGravityField` return an `IcgemError` of the kind `:invalid_field`
    for a degree or an order outside 0 to 65535, `static_coefficient/3` and
    `static_sigmas/3` raise `ArgumentError`, and
    `Sidereon.Forces.SphericalHarmonicGravity.coefficient_at/4` returns its
    `:invalid_input` error.
  - `Sidereon.GNSS.HAS.encode/1`, `encode_with_context/2`, `has_mt1_reference_j2000_s/2`,
    `Sidereon.GNSS.SSR.ingest_has_mt1/5` and `ingest_has_mt1_with_report/5` return
    `{:error, reason}` with the name of the number, such as `"HAS MT1 header mask_id 256 is
    not an integer in 0..=255"`. That includes the `:iode` of an orbit, up to 4294967295,
    for which `encode/1` raised. `Sidereon.GNSS.HAS.PhaseBias.conversion/1` returns
    `:invalid_input`.
  - `Sidereon.GNSS.RINEX.CrinexStream.encode/1` returns `{:error, "unknown CRINEX version"}`
    and `Sidereon.GNSS.RTK.update_epoch/3` returns `{:error, {:invalid_input,
    "state.version", "out of range"}}` for a version that does not fit.
  - `Sidereon.GNSS.SBAS.encode/2` returns `{:error, {:invalid_field, :data}}`,
    `store_from_messages/2` `{:error, {:invalid_field, :bytes}}` for a list with an entry
    that is no integer from 0 to 255 and for an improper list, and `geo_state/2`
    `{:error, {:invalid_field, :ura_index}}`.
- A continuity token with any field changed is
  `{:error, {:invalid_option, :acknowledged_token}}` in `Sidereon.GNSS.SSR.phase_bias/5` and
  in the `:ssr_biases` of `Sidereon.GNSS.PrecisePositioning`. A number that did not fit was
  cut, one that differed from that of the token gave a text, and a field of another kind
  gave `{:error, {:invalid_argument, function}}`. Give the token back as it was returned.
- The functions of `Sidereon.GNSS.RTCM` that write a message return `{:error,
  {:invalid_input, reason}}` for a number that its field cannot hold, such as `"RTCM GPS t_oc
  65536 is out of range"`, where the number was cut to 8, 16 or 32 bits. That concerns the
  GPS, QZSS, BeiDou and Galileo ephemerides, the station coordinates, the antenna descriptor,
  the number and the `:body` of an unsupported message and the `:code_units` of a text
  message, where 256 was written as 0. The other numbers of a text message, which gave
  `"invalid text-message field"`, return the same error. A number beyond 64 bits, a float or
  a text in these fields gave `"Could not decode field :t_oc on %{}"` and gives this form
  too. `minimum_lock_time_ms/2`, `msm_epoch_dt_ms/3` and `msm_signal_rinex_code/2` return the
  same error for any term that does not fit, and `derive_lli/4` raises `ArgumentError`.
- `Sidereon.CCSDS.OEM.encode_kvn/1` and `encode_xml/1` return `{:error, {:invalid_field,
  :"metadata.interpolation_degree", :out_of_range}}` for a negative degree and one beyond
  4294967295, which was cut to 32 bits or raised `ErlangError`, and `:not_an_integer` in the
  place of `:out_of_range` for another term.
- The functions of `Sidereon.GNSS.Navigation.LNAV` that take bits raise `ArgumentError` for a
  bit other than 0 and 1, as for one that is no integer. The numbers from 2 to 255 were taken
  and gave a time or check bits that no message has.
- The functions of `Sidereon.GNSS.Signal.CA` that take a code and
  `Sidereon.GNSS.Signal.Correlator.correlate_against/4` raise `ArgumentError` for a chip
  outside -128 to 127, as for one that is no integer.
- `merge_navcen/2`, `merge_navcen_at/2`, `merge_sat_metadata_at/3`, `diff/2`, `validate/1`,
  `validate_sp3/2`, `validate_sp3!/2` and `to_csv/2` of `Sidereon.GNSS.Constellation` raise
  `ArgumentError` with the reason for a record with an SVN outside 0 to 65535, also in its
  `:source`. The one in the source was left out, and the other one ended in a
  `Protocol.UndefinedError` or in a result that was an error tuple. They name a `:prn`, a
  `:norad_id` and a `:fdma_channel` that does not fit in the same way, and any field of the
  record or its `:source` that holds a term of another kind, such as the SVN `"70"`, which
  counted as absent. `merge_navcen/2` checks the records of a system without a status too.
- `static_coefficient/3` and `static_sigmas/3` of `Sidereon.Forces.IcgemGravityField`,
  `Sidereon.GNSS.Attitude.gps_iia_default_yaw_rate_rad_s/1` and
  `Sidereon.GNSS.HAS.PhaseBias.bias_m/1` return `nil` only where valid arguments have no
  entry. An argument that is not valid raises `ArgumentError`; `bias_m/1` returned `nil` for
  a signal beyond 255. Use `conversion/1` to tell the cases apart without an exception.
- `Sidereon.GNSS.HAS.encode/1` returns `{:error, reason}` for a mask or a block whose list is
  none, where it raised.
- `Sidereon.GNSS.NMEA.accumulator/1` returns
  `{:error, {:invalid_option, :max_sentences_per_epoch}}` for a negative number, which set no
  limit of its own, and for a term that is no integer. Leave the option out for the default.
- The connections of `Sidereon.GNSS.Ntrip` reach a caster at an IPv6 address, bare as in
  `"2001:db8::1"` or in brackets, with and without TLS. They failed with `:nxdomain` or
  `"host is required for url"`. A zone, as in `"fe80::1%eth0"`, selects the interface. The
  `Host` line and the URL that an `:http_client` gets have the address in brackets, where a
  bare one gave `Host: ::1:2101`. With a zone the URL has the form `[fe80::1%25eth0]`, which
  `URI` does not read. A name is connected over IPv4 as before.
- A `:host` of `Sidereon.GNSS.Ntrip` that is no name and no address is refused with
  `{:error, {:invalid_option, :host}}`, and `Sidereon.GNSS.Ntrip.stream/1` raises
  `ArgumentError`: an empty text, one with a port, a scheme or a path in it, such as
  `"caster.example:2101"` and `"caster.example/MOUNT"`, one with brackets that are not one
  pair around an IPv6 address, a name with white space, a control character or one of
  `@`, `?`, `#`, `%` and `\`, a name with a character beyond ASCII, and a binary that is no
  UTF-8. A zone may have a space and none of the other characters. The port was added to a
  host with one a second time, a space or a control character went into the `Host` line, and
  a line break gave `{:error, {:protocol, reason}}`. State the port as `:port` and the path
  as `:mountpoint`. An international name ended the calling process with `:badarg`; write
  its ASCII form, such as `"xn--bcher-kva.example"`.
- `Sidereon.GNSS.Ntrip.stream/1` names a bad port as `"option with a value out of range:
  :port"`, and `sourcetable/2` refuses a bad port before a `:cacertfile` that is not in use,
  as `Sidereon.GNSS.Ntrip.Stream.start_link/1` does.
- `glonass_fdma_channel/1`, `galileo_prn_for_gsat/1` and `glonass_slot_for_number/1` of
  `Sidereon.GNSS.Constellation` return `nil` for every integer without an entry. Beyond 64
  bits they raised `ArgumentError`.

## [4.16.0] - 2026-12-29

### Added

- Every position solve takes any ephemeris source, `t:Sidereon.GNSS.EphemerisSource.t/0`:
  `solve/4`, `solve_batch/3`, `solve_at_exact_epoch/5` and
  `solve_with_placement_pseudoranges/5` of `Sidereon.GNSS.Positioning`, `solve/3` of
  `Sidereon.GNSS.StaticPositioning`, `fde/4` and `robust_fde/4` of `Sidereon.GNSS.QC`, and
  the functions of `Sidereon.GNSS.SPP`, `solve_with_doppler/5` and
  `Sidereon.GNSS.DGNSS`. The second source of `solve_with_fallback/5` may be any of them too. Sources corrected by SSR or SBAS and
  interpolants were refused by most of these functions.
- `Sidereon.GNSS.EphemerisSource.Function` makes an ephemeris source of a function of the
  caller, which returns the position and the clock of a satellite at a time. Every function
  that takes a `t:Sidereon.GNSS.EphemerisSource.t/0` takes it. The function runs in the
  calling process, and a failure in it comes out of the call as it was.
- `Sidereon.GNSS.EphemerisSource.WithIonosphere` puts ionosphere coefficients of the caller
  in the place of those of any source, also the QZSS and NavIC sets, for which the solves
  have no option.
- `Sidereon.GNSS.Velocity.solve/5` takes every ephemeris source. It refused all but SP3 products and broadcast
  ephemerides.
- The static, kinematic and fault-excluding solves of `Sidereon.GNSS.PrecisePositioning`,
  `Sidereon.GNSS.PrecisePositioning.Kinematic` and `Sidereon.GNSS.PrecisePositioning.RAIM`
  take every ephemeris source, where most took SP3 products only. The corrections computed
  before a solve, such as `:solid_earth_tide`, still need an SP3 product and return
  `{:error, {:unsupported_option, key}}` over a source without one.
- `Sidereon.GNSS.RTK.solve_static_reference_station_rinex/5` takes every ephemeris source,
  and `:max_pdop`, `:max_gdop`, `:min_plausible_radius_m`, `:max_plausible_radius_m`,
  `:max_converged_residual_rms_m` and `:coarse_search` for its code solution.
- `:strategy` states the order of the floating-point operations of a solve: `:reference`,
  the default, whose results are as before, `:canonical`, or `:owned_deterministic` for
  positions from pseudoranges. `solve/4` and `solve_broadcast/4` of
  `Sidereon.GNSS.Positioning` take it, as do the static solves of
  `Sidereon.GNSS.PrecisePositioning`, and `solve_rtk_float/1` and `solve_rtk_fixed/1` of
  `Sidereon.GNSS.RTK` as a key of their arguments. `Sidereon.GNSS.EstimationStrategy`
  describes the steps of each strategy and how it resolves integer ambiguities.
- `:solver` of `Sidereon.GNSS.Positioning.solve/4` and `solve_broadcast/4` states the
  least-squares solver.
- `Sidereon.GNSS.QC.residual_diagnostics/3` describes the residuals of any fit, with a
  chi-square test where `:p_fa` is stated.
- `Sidereon.GNSS.QC.validate_solution/2` checks a finished solution, or its values, against
  the limits of the solves, and `no_solution_limits/0` gives the options that switch these
  limits off.
- `:galileo_nequick`, `:sbas_iono_grid` and `:sbas_iono_variance_model` hold in every
  position solve. Over broadcast ephemerides and in several functions they returned
  `{:error, {:unsupported_option, key}}`.
- `:broadcast_options` of `Sidereon.GNSS.Positioning.solve_with_fallback/5` states other
  corrections, models or an initial guess for the solve on the second source.
- `Sidereon.GNSS.Positioning.Solution` has `:residual_rms_m`, the root mean square of the
  residuals, and `metadata.ionosphere_models`, the model that corrected the ionosphere of
  each constellation.
- `Sidereon.Coverage.station_coverage/2` gives for each station the number of visible
  satellites, the highest elevation and the satellites that have no look angle, with the
  reason of each.
- `Sidereon.Constellation.visible_from_detailed/4` tells for each satellite whether it is
  visible, or why it has no position. It takes `:validity` for instants outside the UT1
  table.
- `Sidereon.SGP4.DecayLatch` keeps the first decay of a satellite for later calls. State
  it as `:decay_latch` of `Sidereon.SGP4.propagate_with_decay_latch/3`, whose own latch
  lasts for one call.
- `:code_weight` and `:phase_weight` of the PPP solves state the noise as `1 / sigma`, in
  place of `:code_sigma_m` and `:phase_sigma_m`. Both for one kind are refused.
- `Sidereon.Atmosphere.moderate_indices/0` returns the space weather indices that
  `density/3` took by default.
- `Sidereon.GNSS.Ionosphere.klobuchar_gps_2004_01_01/0` returns the GPS coefficients that
  RTKLIB takes for a file without any, to be stated where none of the day are at hand.
- `Sidereon.GNSS.Geometry`, `Sidereon.GNSS.Observables` and
  `Sidereon.GNSS.Ephemeris.sample/4` take every ephemeris source, as do the functions for
  states and emission media of `Sidereon.GNSS.PreciseEphemeris` and its interpolant. The
  visibility and dilution of precision took SP3 products only. A function of the caller has
  no list of satellites, so `:satellites` states them, which `visible/4`,
  `visibility_series/5`, `passes/5` and `Sidereon.GNSS.Observables.predict_all/4` take now.
- `Sidereon.GNSS.Geometry` computes from lines of sight `cofactor/4`,
  `position_covariance/4` and `error_ellipse/5`, and from design rows of the caller
  `dop_from_design_rows/2` and `cofactor_from_design_rows/2`.
  `ecef_to_enu_rotation/2` and `rotate_covariance_ecef_to_enu/3` go to local axes, and
  `sagnac_rotate_ecef_m/3` and `sagnac_range_m/3` correct for the rotation of the Earth
  during the flight of a signal.
- `Sidereon.GNSS.Observables.transmit_state/5` and `pseudorange_transmit_state/6` give the
  state of a satellite at the transmission of a signal, `states/4` the states of several
  satellites at epochs of the caller, and `media_corrections/4` the delays of the
  troposphere and the ionosphere for a direction.
- `:troposphere` and `:ionosphere` of `Sidereon.GNSS.Observables.predict_ranges/3`. Each row
  has `:range_m` with these delays and `:media`.
- `:max_samples` of `dop_series/5`, `visibility_series/5` and `passes/5` of
  `Sidereon.GNSS.Geometry`, and `:max_rows` of `Sidereon.GNSS.Ephemeris.sample/4`, limit the
  size of a result. A larger one is `{:error, :too_many_samples}` before anything is
  evaluated. The defaults fill 64 GiB of memory.
- `Sidereon.GNSS.EphemerisSource.single_frequency_group_delay_s/3` and
  `ephemeris_variance_m2/4` give the group delay and the variance that a position solve
  takes from a source.
- `Sidereon.GNSS.Frequencies.default_spp_carrier/1` names the carrier that positions from
  one frequency assume for a system.
- Precise positioning takes two signals of one satellite in an epoch, each with an
  `:ambiguity_id` of its own and with other `:signals` or other `:f1_hz` and `:f2_hz`. The
  second one was `{:error, {:duplicate_observation, satellite}}`.
- `:ssr_biases` of the solves of `Sidereon.GNSS.PrecisePositioning` and its modules for
  kinematic and fault-excluding solves corrects the code and the phase with the biases of an
  SSR store, or with biases of the caller as `{:stated, rows}`.
  `Sidereon.GNSS.PrecisePositioning.ssr_bias_report/3` tells which biases the observations
  take, and which are missing and why.
- `:validity` and `:solid_earth_tide_constants` of the same solves, for the corrections
  computed before a solve, as in `Sidereon.GNSS.PPPCorrections.build/4`.
- `Sidereon.GNSS.ARAIM.fault_modes/3` lists the fault modes of a geometry with their
  probabilities, and `Sidereon.GNSS.ARAIM.Geometry.from_solution/3` takes the geometry from a
  position solution.
- The updates of `Sidereon.GNSS.Fusion` with raw observations, `update_tight/3`,
  `update_tight_recorded/4` and `update_tight_time_sync/3`, take every ephemeris source. They
  took SP3 products and broadcast ephemerides only. While a function of the caller runs in
  one of them, reading the filter gives what was before the update, and changing the filter
  or the history returns `{:error, :resource_in_use}`.
- `Sidereon.GNSS.Fusion` has the single steps of the filter for matrices of the caller:
  `ekf_correct/5`, `ukf_correct/5` and `joseph_covariance_update/4` for an update,
  `linearize_error_state/6`, `error_state_transition_matrix/2`,
  `error_state_process_noise/3`, `predict_error_state_covariance/3` and
  `apply_error_state/3` for the error-state model, `covariance_positive_semidefinite/1` and
  `reproject_covariance_psd/1` for a covariance, and `reorthonormalize_dcm/1` and
  `rodrigues_delta_dcm/1` for the attitude.
- `build_rinex_rtk_arc/4`, `build_dual_frequency_rinex_rtk_arc/4`,
  `solve_static_rinex_rtk_baseline/5` and `solve_wide_lane_fixed_rinex_rtk_baseline/5` of
  `Sidereon.GNSS.RTK` take every ephemeris source, where they took SP3 products only.
- `Sidereon.GNSS.RTK` has the single steps before a solve: `prepare_cycle_slips/2` and
  `prepare_dual_cycle_slips/2`, `smooth_code/2`, `apply_elevation_mask/3` and
  `reference_satellites/3`. The epochs that a step returns are those that the next step and
  the solves take.
- `Sidereon.GNSS.RTK.FloatBaselineSolution` and `FixedBaselineSolution` have
  `:baseline_covariance_m2`, the covariance of the baseline in ECEF, as do the float and the
  fixed part of a solution of `Sidereon.GNSS.RTK.MovingBaseline.solve_epochs/2`.
- `:receiver_antenna_corrections` holds in `Sidereon.GNSS.RTK.MovingBaseline.solve_epochs/2`,
  where it returned `{:error, {:invalid_option, :receiver_antenna_corrections}}`.
- `Sidereon.GNSS.RINEX.NavFile` reads a whole RINEX 2, 3 or 4 navigation file as data and
  writes it: the header records, the records of every system, the system time offset, Earth
  orientation and ionosphere frames of RINEX 4, and the blocks that are not decoded, with
  their text. An unchanged file is written as it was read. `add_entry/2` refuses an entry
  that the version of the file cannot hold, and `set_iono_rows/2` states the ionosphere
  coefficients of the header.
- `Sidereon.GNSS.Broadcast.parse_rinex_sbas_records/1` and `sbas_records/1` return the SBAS
  records of a file and of a store, which `Sidereon.GNSS.Broadcast.SbasRecord` evaluates.
- `Sidereon.GNSS.Broadcast.retain/2` returns a store with the records a function of the
  caller accepts.
- `Sidereon.GNSS.Broadcast.select_record_at/3` and `select_by_issue_at/5` return the
  Keplerian record a store selects. `state_by_issue_at/4` evaluates the GPS record with a
  stated issue of data, and `transmit_epoch_clock_at/4` gives the clock that places the
  transmission time of a pseudorange.
- `Sidereon.GNSS.Broadcast.evaluate_orbit/4` and `evaluate_clock/5` evaluate broadcast
  parameters that need not come from a file, with the intermediate values, and
  `evaluate_record/2` a whole record. `clock_bias_s/2`, `eccentric_anomaly/2` and
  `relativistic_clock_correction_s/4` are steps of them.
- `Sidereon.GNSS.Broadcast.GlonassRecord` has `healthy?/1`, `health_flags_word/1`,
  `status_flags_word/1`, `l1_l2_group_delay_s/1`, `single_frequency_group_delay_s/1`,
  `toe_gpst_j2000_s/1` and `clock_bias_s/2`, and
  `Sidereon.GNSS.Broadcast.glonass_frequency_channels/1` gives the channels by satellite.
- `Sidereon.GNSS.Broadcast.beidou_geo?/1` tells whether a BeiDou satellite is
  geostationary.
- `Sidereon.GNSS.BroadcastComparison.compare/4` takes `%{epochs: epochs, velocity_half_s:
  half}` in place of a window, for epochs that are not evenly spaced.
- `Sidereon.GNSS.SP3.header/1`, `comments/1` and `skipped_records/1` give the header of an
  SP3 product, its comment lines and the number of entries the reader left out.
- `Sidereon.GNSS.SP3.clock_record/3` and `clock_records_at/2` give the records with a clock
  and without a position, which `state/3` and `states_at/2` leave out.
- `Sidereon.GNSS.SP3.satellite_coverage/1` gives the runs of epochs and the gaps of the
  positions and clocks of each satellite, and the grid of the epochs.
- `Sidereon.GNSS.SP3.check_sample_continuity/2` checks samples that are in no product as
  `check_continuity/2` checks one.
- `Sidereon.GNSS.SP3.merge_splices_influencing/3` lists the changes of source that influence
  a value of a merged product in a window.
- `Sidereon.GNSS.SP3.precise_ephemeris_positioning_accuracy_samples/1` gives the variances
  that a position solve over the product takes. A source of samples with them weights its
  observations as the product does.
- `Sidereon.GNSS.EphemerisSource.compare_position_series/4` compares the positions and
  clocks of any ephemeris source with a series of
  `Sidereon.GNSS.EphemerisSource.ReferenceState` structs.
- `Sidereon.GNSS.PreciseEphemeris.from_cubic_clock_samples/2` and
  `from_cubic_clock_samples_with_accuracy/3` build a source whose clocks are cubic splines
  instead of lines.
- `Sidereon.GNSS.PreciseEphemerisStateSample.to_inertial/2` turns an earth-fixed position and
  velocity into inertial axes with an evaluated Earth orientation.
- `product_epochs/1`, `product_records/2` and `memory_mapped?/1` of
  `Sidereon.GNSS.PreciseEphemeris.InterpolantArtifact` give the epochs and records of the
  product in an artifact, and whether its file is mapped into memory.
- `Sidereon.GNSS.Bias.phase_osb/5` looks up the phase bias of a satellite in cycles,
  `receiver_code_osb/6` and `receiver_code_dsb/7` the code biases of a receiver, for a system
  or for one satellite, and `code_bias_model_m/7` gives the bias of an ionosphere-free
  pseudorange relative to the observables of the satellite clock.
- `Sidereon.GNSS.Bias.header/1` and `clock_reference/1` give the header of a bias product
  and the observables its clocks refer to. `set_sinex_header/2` and `set_dcb_meta/2` state
  what a product lacks to be written as Bias-SINEX or as CODE DCB.
- `Sidereon.GNSS.Bias.diagnostics/1`, `skipped_lines/1`, `source_lines/1` and
  `line_counts/1` say why a row was not read, and give the lines of the text with what each
  was read as. `Sidereon.GNSS.Bias.Record` has `:slope_reference` and `:epoch_text`, and
  `parse_epoch/1` reads the epochs of a record.
- `:max_epochs` of `Sidereon.GNSS.BroadcastComparison.compare/5` and `:max_samples` of
  `Sidereon.GNSS.Signal.Correlator.replica/2` state how long a window and a replica may be.
- `Sidereon.GNSS.IonosphereFree.coefficients/2` gives both coefficients of the
  ionosphere-free combination.
- `Sidereon.GNSS.SBAS.encode/2` writes a typed message, such as one of `decode/2` with
  changes, and `geo_state/2` gives the position and the clock of a GEO from its navigation
  message. `prn_to_satellite/1` and `satellite_to_prn/1` convert between the broadcast PRN
  and the satellite of RINEX and SP3.
- `Sidereon.GNSS.SBAS.sigma_flt_m/2`, `sigma_tropo_m/1`, `sigma_air_multipath_m/1` and
  `obliquity_factor/1` are the terms of the protection levels.
- `Sidereon.GNSS.SBAS.IonoGrid.variance_at_ipp/3` gives the variance of the vertical delay
  at a pierce point, and `info/1` lists the points that the messages mark as unusable under
  `:unavailable_igps`.
- The functions of `Sidereon.GNSS.SBAS` that take a GEO read `"S20"` besides `"S120"`.
- `Sidereon.GNSS.SSR.code_bias/4` and `phase_bias/5` give a bias of a correction store with
  its status, its age and its solution. `phase_bias/5` also tells whether the phase biases of
  two epochs belong together. `signal/3` names the signal that a service means by a number.
- `Sidereon.GNSS.SSR.applied_corrections/5` gives the solution whose orbit and clock are
  applied to a satellite, or the reason why none is.
- `corrected_position/5` and `corrected_position_at_epoch_query/5` of `Sidereon.GNSS.SSR`
  return `:group_delay_s` and `:degraded`. `:validity` of these functions and of a
  `Sidereon.GNSS.SSR.CorrectedEphemeris` states what happens outside the UT1 table, which
  the nominal attitude reads.
- `Sidereon.GNSS.SSR.vtec/1` returns the ionosphere model of a store and `evaluate_vtec/6`
  evaluates it, with a check of its age.
- `Sidereon.GNSS.RTCM.to_broadcast_record/1` and `/2` convert the ephemeris messages of all
  systems. They converted GLONASS only.
- `Sidereon.GNSS.RTCM.Decoder` decodes a byte stream that arrives in parts.
- `Sidereon.GNSS.RTCM.glonass_code_phase_biases_m/1` gives the biases of message 1230 in
  metres.
- `Sidereon.GNSS.RINEX.CrinexStream` reads a Hatanaka file as a sequence of records and
  writes it.
- `Sidereon.GNSS.RINEX.Observations.edit_header/2` changes fields of the header of an
  observation file.
- `Sidereon.GNSS.QC.multipath_combination_m/5` and `multipath_arc_rms_m/1` compute the
  multipath of a code from series of the caller.
- `fit_source/2` and `drift_source/3` of `Sidereon.GNSS.ReducedOrbit` and of
  `Sidereon.GNSS.ReducedOrbit.Piecewise` fit a compact orbit to an SP3 product or an element
  set, and compare one with it. `Sidereon.GNSS.ReducedOrbit.sample_source/2` gives the
  positions they work on, with the reason of each step without one. The comparison needs a
  model in the time scale of the source and returns
  `{:error, {:time_scale_mismatch, model_scale, source_scale}}` for another one.
- `:validity` of `Sidereon.GNSS.ReducedOrbit` and `Sidereon.GNSS.ReducedOrbit.Piecewise`
  states what happens outside the UT1 table: `:strict`, the default, refuses as before, and
  `:permissive` works with the long-term UT1. The results name the side in `:degraded`.
- `Sidereon.ground_track_with_validity/3` and
  `Sidereon.Coverage.look_angles_with_validity/4` take `:validity` in the same way, as do
  `ground_tracks_detailed/3`, `look_angle_arcs_detailed/4` and
  `look_angle_arcs_at_instants_detailed/4` of `Sidereon.Constellation`, whose outcomes have
  `:degraded` in addition.
- `Sidereon.GNSS.ReducedOrbit` takes the time scales `"TCG"`, `"TCB"`, `"GLONASST"` and
  `"QZSST"` too.
- `Sidereon.Conjunction.find_tca_conjunctions_propagated/6` and
  `screen_tca_conjunctions_propagated/7` propagate the covariances of both satellites to
  each approach, with the forces, the integration and the process noise of the caller.
  `collision_probability_at/3` and `collision_probability_propagated_at/5` give the
  probability at an approach that was already found.
- `Sidereon.Conjunction.screen_states/2` screens state vectors at one epoch, and
  `screen_positions/2` gives the pairs of positions that are close.
- `Sidereon.SGP4.propagate/3`, `Sidereon.propagate/3` and
  `Sidereon.Constellation.propagate_all/3` take `:opsmode`, and a split UTC Julian date
  `{whole, fraction}` in the place of a `DateTime`. `Sidereon.SGP4.propagate_many/3` and
  `propagate_batch_at/3` propagate one and several satellites to many times. The times of
  `propagate_with_decay_latch/3` may be split dates.
- `Sidereon.Format.OMM.encode_json_array/1` and `encode_csv/1` write several messages into
  one text. They refuse the comments that the format cannot hold, all but a single header
  comment.
  `encode_json_array_discarding_comments/1` and `encode_csv_discarding_comments/1` leave
  them out.
- `Sidereon.Format.TLE.encode_catalog_number/1` and `decode_catalog_number/1` convert
  between a catalog number and its five characters.
- `Sidereon.GNSS.Time.Instant` converts an instant in a stated time scale from and to
  calendar fields, day of the year, week and seconds of the week, seconds since J2000,
  Julian date, and Unix time in its own scale or in UTC. Whole counts take a stated
  `:rounding` and `:leap_second`, and are refused without them where they are not exact.
  Refusals are `Sidereon.GNSS.Time.ConversionError`.
- `Sidereon.GNSS.Time.time_scales_at/2` gives the time scales of any stated time, with own
  tables and a rule for UT1, and `Sidereon.EOP.TimeScales.julian_date/2` the Julian date in
  UT1, TT, TDB, TCG or TCB. `check_ut1_coverage/2` checks a date against the UT1 table
  before a computation.
- `Sidereon.GNSS.Time` converts between TT and TCG and between TDB and TCB, adds and
  subtracts Julian dates in two parts, gives the calendar time of a Julian date, a Julian
  day number or seconds since J2000, and tells with `label_states_time?/3` whether an epoch
  label states an instant.
- `Sidereon.Coordinates.rotation_matrix/4` gives the rotations between GCRS, ITRS and the
  mean and true equator of date, and `convert_position/5` converts between GCRS and ITRS,
  with a stated pole and rule for UT1 and at any stated time. `gcrs_to_teme/3`,
  `sidereal_time/2`, `mean_sidereal_time_at_j2000_seconds/1` and `itrs_to_topocentric/2`
  are new too.
- `Sidereon.Iers2010EarthOrientationProvider.EarthOrientationHandle.at/2` gives an
  orientation without a provider. A handle also converts positions and states in kilometres
  in both directions, and gives its matrices, pole and time scales.
- `Sidereon.Bodies` finds the instants at which the Sun crosses an elevation and gives its
  elevation. `apparent_geocentric/4` and `apparent_topocentric/5` give the apparent place of
  a body from the built-in series or a kernel.
- `:validity` of `sun_az_el/3`, `moon_az_el/3` and `moon_illumination/3` of
  `Sidereon.Bodies` and of the functions of `Sidereon.Astro.Observe` states what happens
  outside the UT1 table. `sun_elevation_deg_with_validity/3`,
  `moon_elevation_deg_with_validity/3`, `find_sun_elevation_crossings_with_validity/4`,
  `find_moon_elevation_crossings_with_validity/4`, `find_moon_transits_with_validity/4` and
  `Sidereon.Astro.Almanac.meridian_transits_with_validity/5` take it for a number and for
  events.
- `Sidereon.Astro.Almanac.moon_phase_deg/2` gives the phase angle of the Moon at a UTC time,
  and `ecliptic_position/3` the ecliptic longitude and latitude of a position.
- `:polar_motion` of `Sidereon.sun_moon_ecef/2` states the pole.
- `Sidereon.FrameCatalog.parameters_at/3` gives the parameters of a transformation at an
  epoch.
- `Sidereon.Ephemeris.Kernels` searches several kernels in their load order.
  `Sidereon.Ephemeris.state/5` answers in a stated inertial frame, `file_record/1` and
  `read_directory/1` give the file record, `evaluate_segment/4` evaluates one stated
  segment, and `inertial_frame_name/1` and `inertial_frame_rotation/2` describe the built-in
  frames.
- A propagation takes the gravitational parameter of the caller: `:mu_km3_s2` in
  `propagate/3`, `propagate_covariance/4`, `propagate_state/3` and the functions with a
  context of `Sidereon.Propagator`, for `[:twobody]` and `[:twobody, :j2]`.
  `covariance_ephemeris/4` keeps the covariances of a propagation, and
  `Sidereon.Propagator.CovarianceEphemeris.covariance_at/2` gives one between two epochs.
- `Sidereon.Forces.state_derivative/3` gives the rates of position and velocity under a force
  model, and `difference_quotient_partials/4` the partial derivatives of an acceleration by
  central differences, for a model or a function of the caller.
- `Sidereon.Forces.SolidEarthTideGravity` and `SolidEarthPoleTideGravity` are the tides with
  stated constants, usable as force models, and give the corrections of the gravity
  coefficients.
- `Sidereon.Forces.SphericalHarmonicGravity.from_normalized_coefficients/2` and
  `from_normalized_ascii_table/2` make a gravity model of the caller's coefficients, and
  `earth_egm96_truncated/2` EGM96 with the gravitational parameter of the propagation.
- `Sidereon.Atmosphere.nrlmsise00/3` gives every species of NRLMSISE-00 and both temperatures,
  and takes the switches of the model and a local solar time. `local_solar_time/2` and
  `default_switches/0` give what it uses without them.
- `Sidereon.EventFinder` finds the crossings, extrema and state changes of a function of time,
  and halves an interval around a zero.
- `Sidereon.GNSS.Scenario` simulates over ephemeris sources and IONEX products of the caller
  (`:source`, `:ionex`) and takes a limit of epochs (`:max_epochs`). `source_fingerprint/3` and
  `ionex_fingerprint/1` give the digests that such a scenario states. `validate/1`, `epochs/2`
  and `satellites/1` read a scenario without a simulation, `spp_observations/2` gives the
  pseudoranges of an epoch for a position solve, and `to_rinex/1` a RINEX product.
- `Sidereon.GNSS.Ionosphere.broadcast_delay/5` evaluates a broadcast model at an instant of any
  time scale, and `galileo_effective_ionisation_level/2` gives the level of the Galileo
  coefficients.
- `Sidereon.Tides.OceanLoading` reads and writes ocean loading coefficients in BLQ files.
- `Sidereon.SpaceWeather.days/1`, `day/2` and `monthly/1` give the rows of a table with every
  value of the file as `Sidereon.SpaceWeather.Day`.
- `Sidereon.GNSS.Signal.Analysis.cboc_6_1_1_over_11/1` is the modulation of the two Galileo E1
  components, and `weighted/1` a sum of modulations.
- `Sidereon.Geofence.distance_to_boundary_planar_fast/2`, `planar_fast_path_applies/2` and
  `edge_count/1`.
- `Sidereon.GNSS.ExactCache.build_commit_record/6`, `verify_commit_record/6` and
  `identity_sha256/1` for a store that keeps the commit records of the cache.
- `Sidereon.GNSS.Distribution.failure_types/0`, `failure_type_of_status/2`,
  `retryable_status?/1`, `failure_outcome/2` and `own_host_failure?/1` classify a failed
  request.
- `Sidereon.GNSS.Data.Catalog.station_obs_url/3` and `station_obs_protocol/0`, and
  `Sidereon.GNSS.Data.hgt_to_dted/3`, which converts a tile of SRTM heights.

### Changed

- The engine dependencies are `sidereon` 4.16.0, `sidereon-core` 4.16.0 and
  `trust-region-least-squares` 0.15.0.
- An SP3 product without epochs is a product. `Sidereon.GNSS.SP3.merge/2` restricted to a
  system that no input has, and a file that has a header alone, returned
  `{:error, :missing_coverage}`. They return the product now, whose `epoch_count/1` is 0 and
  whose `coverage/1` has `nil` for both ends. Check `epoch_count/1` where the error was
  matched.
- `code_osb/5` and `code_dsb/6` of `Sidereon.GNSS.Bias`, and the same with `!`, take the time
  scale of the epoch as an option. Write `time_scale: :gpst` in the place of `:gpst` as the
  last argument, which returns `{:error, {:invalid_option, :opts}}` now.
- An unknown `:time_scale` or `:receiver_system` for a CODE DCB file returns
  `{:error, {:invalid_option, key}}`. The first gave a text as the reason and the second
  raised for an atom.
- `Sidereon.GNSS.Velocity.solve/5` over an SP3 product keeps the fraction of a second of
  the epoch in one number, as it does over broadcast ephemerides. A result may differ from
  the old one in its last digits.
- Every position solve corrects the ionosphere and the troposphere by default, as the
  solves of observation files did. The functions of `Sidereon.GNSS.Positioning`,
  `Sidereon.GNSS.StaticPositioning` and `Sidereon.GNSS.QC` did not, so that a call without
  options was off by up to tens of metres. State `ionosphere: false, troposphere: false`
  for the old position, in particular for pseudoranges that are free of these delays. The
  same two options restore it for `solve_with_fallback/5` and for `Sidereon.GNSS.SBAS`. A
  source without coefficients of the ionosphere returns an error without them, see below.
  `solve_broadcast/6` of `Sidereon.GNSS.SBAS` corrected the ionosphere only with a grid; it
  takes the coefficients of the navigation product without one. `Sidereon.GNSS.DGNSS` still
  applies neither, because the difference removes them, and precise positioning is as before.
- Every solve over a `Sidereon.GNSS.SBAS.CorrectedEphemeris` that corrects the ionosphere
  takes the fresh grid of the GEO, as `solve_broadcast/6` did, also for assembled and solved
  observation files and RTCM messages and for the second source of `solve_with_fallback/5`.
  Satellites outside the grid are left out with `:sbas_iono_uncovered`. State
  `:klobuchar_alpha` and `:klobuchar_beta`, or a model as `:galileo_ionosphere`, for the
  coefficients of the navigation product. The metadata has the model in
  `:ionosphere_models`.
- QZSS and NavIC pseudoranges are solved without a GPS set where the receiver is inside the
  area of their own one. Elsewhere such a solve returns
  `{:error, :missing_klobuchar_coefficients}`.
- The SBAS obliquity factor takes the Earth radius 6378.1363 km in place of 6371 km, which
  moves the protection levels of `Sidereon.GNSS.SBAS` in the fourth digit.
- `Sidereon.GNSS.RTK.update_epoch/3` refuses a state whose `:version` is not that of the
  filter, and a state or an epoch that names an ambiguity twice.
- `Sidereon.GNSS.RTK.solve_arc/2`, `solve_static_arc/2` and the wide-lane and
  ionosphere-free arcs return `{:error, {:duplicate_observation, satellite}}` for a satellite
  that the base or the rover of an epoch names twice. They took one of the two observations.
- `Sidereon.GNSS.PrecisePositioning.solve_velocity_least_squares/3` refuses a satellite named
  twice, with a `VelocitySolveError` of kind `:invalid_input`. It counted twice.
- `Sidereon.GNSS.QC.raim_fde_design/2` and `Sidereon.Reliability.reliability_design/2` refuse
  two rows with one name as `:invalid_design`, and `Sidereon.Reliability.reliability_araim/3`
  and `Sidereon.GNSS.SBAS.sbas_protection_levels/3` a satellite named twice as
  `:insufficient_geometry`. Both rows counted. Give each row a name of its own.
- `residuals_m` of `Sidereon.GNSS.PrecisePositioning.solve_float/4` has the ambiguity as its
  key, as `ambiguities_m` does. This is the satellite, unless an observation states another
  `:ambiguity_id`: then read the residual under that name.
- The functions of `Sidereon.GNSS.Time` refuse a month or a day that the calendar does not
  have, such as 2021-02-29. They counted on from the end of the month or the year. Those that
  take an epoch return `{:error, {:value_out_of_range, field, value}}`, `leap_seconds/3`,
  `gps_utc_offset_s/3` and `tai_utc_offset_s/3` `{:error, {:invalid_input, field}}`, and
  `leap_seconds_batch/1` `{:error, {:invalid_date, index}}` with the place in the list.
  `second_of_day/1` reads no date.
- `try_position_optional_clock_selected_at_j2000_s/4` of `Sidereon.GNSS.EphemerisSource` and of
  the sources returns `{:error, {:bad_sat_id, id}}` for a malformed satellite. It returned a
  text.
- The refusal of `Sidereon.GNSS.Bias.write_bias_sinex/1` for a CODE DCB product with receivers
  names the DOMES number, which Bias-SINEX has no place for. The reason was
  `cannot fit format`.
- `Sidereon.GNSS.SSR.corrected_position/5` returns
  `{:error, {:ut1_outside_coverage, reason}}` where the nominal attitude needs UT1 outside
  its table. It returned `{:error, :not_found}`.
- `Sidereon.GNSS.RTCM.to_broadcast_record/2` returns `{:error, :invalid_ephemeris}` for a
  message that is not an ephemeris, in place of `{:error, :invalid_glonass_ephemeris}`.
- `Sidereon.GNSS.StaticPositioning.solve/2` names the epoch whose observations or time cannot
  be read: `{:error, {:epoch_input, index, :invalid_input}}` in place of
  `{:error, :invalid_input}`, and the same around `:invalid_epoch`.
- A solve with the ionosphere takes the GPS coefficients of its source where none are
  stated. It took zeros, which stand for a fixed set of the year 2004. A source without
  coefficients, such as an SP3 product, returns
  `{:error, :missing_klobuchar_coefficients}`, for a static solve
  `{:error, {:epoch_input, index, :missing_klobuchar_coefficients}}`. State
  `:klobuchar_alpha` and `:klobuchar_beta`, take the product with
  `Sidereon.GNSS.SPP.RinexSppSource.with_broadcast_context/2`, or state
  `ionosphere: false`. One of the two options without the other returns
  `{:error, {:missing_field, key}}`, and eight zeros state no coefficients. This includes
  `Sidereon.GNSS.Positioning.solve_rtklib/4`, whose error is a `RtklibSppError`.
- Galileo takes NeQuick-G by default where the source or `:galileo_nequick` gives its
  coefficients, `galileo_ionosphere: :broadcast`, in place of the GPS Klobuchar model. State
  `galileo_ionosphere: :gps_klobuchar` for the old result, also for the solves of
  observation files, whose position moves by a metre or two with Galileo alone and by some
  decimetres among other systems. `:nequick_g` requires the
  coefficients over every source, no longer over broadcast ephemerides alone. QZSS and
  NavIC take the coefficients of their own messages.
- The coefficients of BeiDou go into the model of its interface document, with its own
  geometry and a delay on B1I. They went into the GPS form of the model. Solves with BeiDou
  change by up to 2 m by day. `solve_rtklib/4` keeps the form of RTKLIB.
- `pseudorange_code: :ionosphere_free` with the ionosphere correction returns
  `{:error, {:incompatible_options, [:pseudorange_code, :ionosphere]}}`: the combination has
  no delay left to correct. State `ionosphere: false` beside it.
- `:codes` of the RINEX and RTCM functions of `Sidereon.GNSS.SPP` changes the systems that
  it names, and the others keep the codes of the file version. The others were left out
  before. State `:satellites` to select them. An empty list for a system, a repeated code
  and one that the system does not have return `{:error, {:invalid_option, :codes}}`.
  Without `:codes` the RTCM functions take the codes that MSM messages carry.
- `Sidereon.GNSS.RINEX.Observations.pseudoranges/3` takes `:codes` in the same way: the
  systems that it does not name keep their default codes, where they gave no pseudorange.
  Filter the result by the letter of the satellites for one system. An empty list for a
  system, which gave none of its pseudoranges, is refused.
- Data or a model of a correction that is on by default are accepted without its switch:
  `{:error, {:option_requires, key, :ionosphere}}` remains for `:beidou_klobuchar` beside
  `ionosphere: false` alone. A value that is malformed or that the solve would not use, such
  as `nequick_g_arithmetic: :fast` where no coefficients of NeQuick-G are at hand, returns
  `{:error, {:invalid_option, key}}` over every source.
- `Sidereon.GNSS.QC.raim/2` and `fde/4` refuse a map or list of weights that leaves out a used
  satellite, an empty one included, with the kind `:invalid_weight`. Such a satellite had
  the weight 1. State `weights: :unit` for that.
- A file assembled over a source without GPS coefficients has `klobuchar: nil` in
  `Sidereon.GNSS.SPP.EpochInputs`. `:galileo_nequick` holds the coefficients unless
  `:gps_klobuchar` is stated.
- Coefficients stated as `:beidou_klobuchar` hold for both solves of
  `Sidereon.GNSS.Positioning.solve_with_fallback/5`. They held for the broadcast solve alone.
- `Sidereon.Atmosphere.density/3` needs `:f107`, `:f107a` and `:ap`. It took a moderate day
  for one that was left out, which can be wrong several times over at 400 km. A missing one
  returns `{:error, {:missing_field, key}}`. State the values of the day, or those of
  `moderate_indices/0` for the old result.
- `Sidereon.GNSS.Fusion.filter_config/2` and `Sidereon.GNSS.Fusion.ImuSimulator.new/2` need the
  sensor, and `Sidereon.GNSS.Fusion.new/2` and `from_state_bytes/2` the configuration. They
  took `:mems`. State it for the old result.
- `:integer_ratio_threshold` of the fixed PPP solves takes `0` for no ratio test, as the RTK
  solves do. It was refused. A threshold between 0 and 1 is refused by the RTK solves too,
  where it accepted every set of integers.
- A PPP standard deviation whose inverse is no finite number, or that is itself none,
  returns `{:error, {:invalid_sigma, key}}`.
- `:base_satellite_positions_m` and `:rover_satellite_positions_m` of an RTK epoch are refused
  as `{:error, {:empty_satellite_positions, key, epoch_index}}` when they are stated without
  positions. An empty map gave the common positions. Leave the key out for these.
- `Sidereon.GNSS.Data.fetch_merged_sp3/3` refuses the options that no merge takes, such as
  `:outlier_reject` beside `combine: :mean`, before the first download, not after the last.
- `:max_age_s` of the downloads of `Sidereon.GNSS.Data` has to be a finite number from 0. Other
  terms, such as `"3600"` or `-1`, counted as an age that every cached file exceeds, and return
  `{:error, {:invalid_option, :max_age_s}}`.
- `:ccsds_opm_vers`, `:ccsds_oem_vers` and the `:version` of a TDM are `nil` in a new struct and
  written as the version that the package writes, 2.0. A struct that was read has the version
  of its text, as before.
- `Sidereon.Observation.satellite_visual_magnitude/4` can be called without the range of the
  standard magnitude, which is 1000 km then.
- `Sidereon.GNSS.QC.repair_obs_text/2` sorts and joins the epochs between two event or cycle
  slip records, and the events keep their place. A file with such records was left unsorted.
- A download makes no further attempt once `:total_timeout_s` is over, and none whose wait
  would end after it. The wait ended with the time and one more request followed, whose
  answer was not used. A redirect that arrives after the end is not followed either. The
  result is the timeout, as before.
- `:timeout` of the functions of `Sidereon.GNSS.Data` and `Sidereon.GNSS.Distribution` is a
  number of milliseconds and `:timeout_s` one of seconds. In both, an integer up to 1000
  counted as seconds and a larger one as milliseconds, so that `timeout_s: 1200` meant
  1.2 s and `timeout: 30` meant 30 s. State `timeout: 30_000` or `timeout_s: 30`. Values
  that are not positive return `{:error, {:invalid_option, key}}`, as do a negative
  `:backoff` or `:backoff_s`. Two options for one time, such as `:timeout` with
  `:timeout_s`, return `{:error, {:incompatible_options, keys}}`; `:timeout` and
  `:backoff` won.
- `Sidereon.Coverage.try_visible_mask/2` and `try_access_counts/2` return the error of the
  first cell that has one. They took the cell as not visible, so that a satellite whose
  elements SGP4 refuses looked like one below the horizon. A plain `:error` returns
  `{:error, {:invalid_input, "cell", "input cell is an error"}}`. To keep the other
  satellites, take `station_coverage/2`.
- `Sidereon.Constellation.visible_from/4` returns
  `{:error, {:satellite, satellite_index, reason}}` for a satellite without a position at
  that time, as `passes/5` does. It left out one whose elements SGP4 refuses or that
  decayed, as if it were below the horizon. `visible_from_detailed/4` keeps the others.
- `Sidereon.GNSS.QC.repair_nav_text/2` takes `:sort_records` and `:drop_unsupported`. It
  accepted the options for observation files as well and ignored them. They return
  `{:error, {:invalid_option, key}}`. Leave them out.
- The solves of `Sidereon.GNSS.PrecisePositioning` refuse a value that is no ephemeris
  source with `{:error, :invalid_source}`, where some raised `FunctionClauseError`, and a
  product whose handle is not one of this package with
  `{:error, "expected an ephemeris source handle"}`, as the other solves do. It was
  `{:error, {:invalid_argument, name}}`. A float solution of another kind given to
  `solve_ppp_fixed/4` or `solve_ppp_fixed_detailed/4` returns
  `{:error, {:invalid_field, :float_solution}}`.
- `Sidereon.GNSS.Observables` assumes no carrier. It took 1575.42 MHz for every satellite.
  Without `:carrier_hz` the key `:doppler_hz` is `nil`, and the ionosphere returns
  `{:error, {:missing_field, :carrier_hz}}`. State `carrier_hz: 1575.42e6` for the old
  result, or the carrier of the signal, for which `Sidereon.GNSS.Frequencies` has the values.
- `Sidereon.GNSS.Observables.predict_all/4` returns `{:error, reason}` for a source or an
  option that is refused.
- `Sidereon.GNSS.Geometry` refuses a malformed entry of `:satellites` or `:systems` with
  `{:error, {:invalid_option, key}}`, where it left the entry out, and both options together
  in `dop/4` and `dop_series/5` with
  `{:error, {:incompatible_options, [:satellites, :systems]}}`. It ignored `:systems` then.
  A satellite named twice in `:satellites` returns
  `{:error, {:invalid_input, "satellites", "G05 is named twice"}}`.
  It counted twice, which made the dilution of precision too small. State each one once.
- An epoch has to lie within the records of the satellites that a function of
  `Sidereon.GNSS.Geometry` looks at, where it had to lie within those of the whole product.
  Outside them the answer is `{:error, :outside_coverage}`, unless `extrapolate: true` is
  stated.
- `Sidereon.GNSS.Ephemeris.sample/4` gives a gap for an epoch outside the records that a
  precise source has of the satellite. It extrapolated. State `extrapolate: true` for the
  old rows. A satellite id that is malformed returns `{:error, reason}`.
- `:epoch_grid` of `Sidereon.GNSS.PreciseEphemeris.observable_states_at_j2000_s/4` takes
  `:sp3_civil` alone, over a source with a precise product. Another value returns
  `{:error, {:invalid_option, :epoch_grid}}` and another source
  `{:error, {:unsupported_option, :epoch_grid}}`. Both had no effect.
- `look_angle_arcs/4`, `look_angle_arcs_at_instants/4` and `ground_tracks/3` of
  `Sidereon.Constellation` return `{:error, {:satellite, index, reason}}` for a satellite
  that fails, and the reason alone for a station that is refused. They returned an empty
  list in the place of the satellite. The functions with `_detailed` keep the others.
- The functions with `_detailed` of `Sidereon.Constellation` give a satellite whose elements
  are incomplete or out of range its own `:error`. The whole call failed, with
  `{:error, {:invalid_satellites, list}}` or `{:error, :invalid_input}`.
- `Sidereon.Constellation` names a satellite with incomplete elements as
  `{:error, {:satellite, index, reason}}`, where it was
  `{:error, {:invalid_satellites, [{catalog_number, {:error, reason}}]}}`.
- `Sidereon.Constellation.propagate_all/3` gives a time that is no `DateTime` as
  `{:error, {:invalid_field, :datetime, value}}` for each satellite, where it was
  `{:error, {:task_exit, reason}}`.
- `Sidereon.SGP4.propagate/3` divides a time into day and fraction at noon, as
  `Sidereon.Passes` does. The division was at midnight. A state moves by less than
  1e-10 km. `propagate/3` with `{whole, fraction}` and the midnight before as `whole` gives
  the old one.
- A malformed `:process_noise` of `Sidereon.Propagator.propagate_covariance/4` and
  `Sidereon.Covariance` returns `{:error, {:invalid_option, :process_noise}}`. It raised.
- The results of `sun_az_el/2`, `moon_az_el/2` and `moon_illumination/2` of `Sidereon.Bodies`
  and the observations of `Sidereon.Astro.Observe` have `:degraded` in addition: `nil`, or
  the side of the UT1 table they depart from. A comparison with a whole map has to name it.
- An instant outside the UT1 table gives `{:error, {:ut1_outside_coverage, side}}` in
  `Sidereon.Bodies`, where it gave `{:error, :invalid_input}`, and in
  `Sidereon.Astro.Observe` and `Sidereon.Astro.Almanac.meridian_transits/5`, where it gave a
  text. Match the tuple, or state `validity: :permissive` to compute with the long-term UT1
  there.
- `:mu_km3_s2` in a propagation of `Sidereon.Propagator` takes effect for `[:twobody]` and
  `[:twobody, :j2]`. It returned `{:error, {:unsupported_option, :mu_km3_s2}}`. Beside another
  force model it returns `{:error, {:incompatible_options, [:forces, :mu_km3_s2]}}`: leave it
  out there. A value that is not above zero is `{:error, {:invalid_option, :mu_km3_s2}}`.
- `Sidereon.GNSS.Scenario` returns `{:error, {:missing_field, key}}` or
  `{:error, {:invalid_field, key}}` for a scenario map with a missing, unknown or wrong field.
  A missing field raised `KeyError`, a wrong one another exception, and an unknown one was
  passed over.
- In a scenario map, a signal states its three observables and `:carrier_hz`, or none of them.
  A missing one was filled in with that of C/A on 1575.42 MHz, which belongs to another signal
  than the stated ones. GLONASS, BeiDou and NavIC have no such default: state the four.
- In a scenario map, a clock, `:thermal_noise` and `:multipath` with values need `:enabled`.
  Without it their values had no effect: add `enabled: true`, or leave the values out.
- The troposphere of a scenario is `kind: :saastamoinen_niell` with `:pressure_hpa`,
  `:temperature_k` and `:relative_humidity`. `kind: :saastamoinen` returned an error in every
  simulation, and is refused now as `{:error, {:invalid_field, :kind}}`.
- A scenario is read to the nearest number. The last digit of some numbers was off by one unit,
  so a simulation can differ in the last digits, and with it `:determinism_fingerprint`.
- `Sidereon.GNSS.Staleness.select_ionex/3` and `select_ionex_over_range/4` take a fraction of a
  second, a `DateTime` and an instant with its time scale. They returned an error.

### Removed

- `solve_ppp_auto_init_float_with_strategy/4` and `solve_ppp_auto_init_fixed_with_strategy/4`
  of `Sidereon.GNSS.PrecisePositioning`. State `:strategy` as an option of
  `solve_ppp_auto_init_float/3` and `solve_ppp_auto_init_fixed/3`.
- `sample/6` and `sample!/6` of `Sidereon.GNSS.SSR` and `sample/7` and `sample!/7` of
  `Sidereon.GNSS.SBAS`. Make a `CorrectedEphemeris` of the same module and give it to
  `Sidereon.GNSS.Ephemeris.sample/4` with a window
  `%{from: from, to: to, step_s: step_s}`. It returns the list of
  `Sidereon.GNSS.Ephemeris.Row` without `:ok`.
- The type `t:Sidereon.GNSS.Observables.ephemeris_source/0`. Write
  `t:Sidereon.GNSS.EphemerisSource.t/0`.

### Fixed

- `:timeout`, `:timeout_s` and `:total_timeout_s` of a download take effect up to 4294967295 ms,
  the longest wait of the runtime, and a larger value counts as this one. It raised.
- `Sidereon.GNSS.Fusion.restore_state/2` leaves the filter as it was when it refuses a state.
- A coarse search with QZSS or NavIC alone goes on after a start that leads outside the area
  of their coefficients. It ended there with
  `{:error, :missing_klobuchar_coefficients}`, which is the result now only where no start
  reaches a position.
- The message time of an SBAS record in a RINEX 2.10 navigation file is read as the second of
  the day, which that version states. It was taken for a second of the week, so that around
  midnight another record could be chosen. `Sidereon.GNSS.Positioning.solve_rtklib/4` and
  the selection policy `:rtklib_nearest_reference` order the records as RTKLIB does, as
  before.
- The examples of the README, the guides and the notebooks run. Several called functions
  that the package does not have, such as `Sidereon.Conjunction.find/3`, and the notebooks
  solved SP3 positions without a word on the ionosphere.
- `Sidereon.EclipseSeason.constellation_seasons_serial/4` and
  `constellation_seasons_parallel/4` take a satellite without an attitude law, as documented:
  it has its eclipse seasons and no turns. They raised `ArgumentError`.

## [4.15.0] - 2026-12-28

### Added

- `Sidereon.GNSS.SPP.EpochInputs`, the inputs assembled from RINEX or RTCM, hold everything
  that the solve reads: `:klobuchar`, `:beidou_klobuchar`, `:met`, `:robust`,
  `:pseudorange_code` and `:sbas_iono_grid` in addition. An epoch solved again with them
  gives the same bits as `Sidereon.GNSS.SPP.solve_spp_from_rinex_obs/3`. Code that builds
  the struct itself has to state `:klobuchar` now. `:beidou_klobuchar` is `nil` for an epoch
  without the ionosphere correction.

### Changed

- The engine dependencies are `sidereon` 4.15.0, `sidereon-core` 4.15.0 and
  `trust-region-least-squares` 0.15.0.
- `Sidereon.GNSS.Ntrip`: every option that ends in `_s` is a number of seconds, integer or
  float. An integer above 1000 was read as milliseconds, so that `stall_timeout_s: 1200`
  meant 1.2 s. State `1.2` for that. A wait of 0 seconds or less becomes one of 1 ms, and
  one longer than 4294967295 ms, about 49.7 days, ends there.
- `Sidereon.GNSS.Velocity.solve/5` with `observable: :doppler` and the Doppler rows of
  `Sidereon.GNSS.Positioning.solve_with_doppler/5` need the carrier of each satellite.
  Without one they took GPS L1, which gives a wrong velocity for every other signal. They
  return `{:error, {:missing_carrier, satellite}}` now. State `:carrier_hz`,
  `:carrier_hz_by_sat` or, in a row, the carrier as the third element. A row with `nil` as
  its carrier returns the same error.
  `doppler_to_range_rate/1` and `range_rate_to_doppler/1`, which took GPS L1 as well, are
  gone; `doppler_to_range_rate/2` and `range_rate_to_doppler/2` take the carrier
  and return `{:error, {:invalid_carrier, value}}` for one that is no positive number.
- `Sidereon.GNSS.Velocity.solve/5` refuses `:carrier_hz` with
  `{:error, {:invalid_option, :carrier_hz}}` where it has no effect, also when it states
  GPS L1: with range rates and beside `:carrier_hz_by_sat`.
- The readers of CODE DCB files in `Sidereon.GNSS.Bias` need `:pair`, `:year` and `:month`
  as soon as an option about the content of the file is stated. A missing pair was taken as
  P1-C1. One that is missing returns `{:error, {:missing_field, key}}`, and a value that is
  no pair, year or month `{:error, {:invalid_option, key}}`. Without options the title of
  the file still states them.
- `Sidereon.GNSS.Bias.code_osb/5` and `code_dsb/6` read the epoch in the time scale of the
  product when no scale is stated. They assumed GPS time, and refused every epoch of a
  product in another scale. A stated scale other than that of the product is still refused.
- `Sidereon.GNSS.Ionosphere.galileo_nequick_g_delay/8` needs the time scale of its civil
  time, as `time_scale: :gst` for example. `galileo_nequick_g_delay/7` took GPS time and
  returns `{:error, {:missing_field, :time_scale}}` now. State `time_scale: :gpst` for the
  same number as before.
- `Sidereon.Propagator.propagate/3`, `propagate_covariance/4` and
  `propagate_covariance_with_context/5` need `:epoch_tdb_seconds`, the epoch of the state.
  Without it they took J2000, which places the Sun, the Moon and the Earth's rotation at a
  wrong time. They refuse such a call with the reason `{:missing_field, :epoch_tdb_seconds}`
  now. State `epoch_tdb_seconds: 0.0` for the same result as before.
- `Sidereon.Passes.predict/5`, `predict_exact/5` and `predict_exact_with_validity/5` return
  the reason of SGP4 for elements that it refuses, and `{:sgp4, code}` for a satellite
  without a state anywhere in the window, such as one that decayed before it. They
  returned an empty list. A search of `predict/5` that fails returns its reason, such as
  `{:invalid_input, "end_time", "too many samples"}`, in place of `{:nif_error, text}`.
  Elements out of range give `{:invalid_input, field, reason}`, such as
  `{:invalid_input, :eccentricity, reason}`, in place of `:invalid_input`.
- `Sidereon.Constellation.passes/5` and `exact_passes/5` return
  `{:error, {:satellite, satellite_index, reason}}` when the search of a satellite fails,
  such as one whose elements SGP4 refuses, one that decayed before the window or one that
  needs too many sampling steps. If several fail, a satellite with refused elements is named
  first, otherwise the one with the lowest index. `passes/5` left such a satellite out.
  `exact_passes/5` did so for one that SGP4 refuses or that decayed, and returned any other
  reason without the satellite. To keep the passes of the other satellites, call
  `passes_detailed/5` or `exact_passes_detailed/5`, which give each satellite its own error.
- `Sidereon.Constellation.passes/5` refuses a station that is out of range with
  `{:error, {:invalid_input, field, reason}}`. It returned an empty list.
- `Sidereon.Constellation.passes_detailed/5` and `exact_passes_detailed/5` return
  `{:sgp4, code}` as the error of a satellite that decayed before the window, no longer an
  empty list, and `{:invalid_input, field, reason}` as that of a satellite whose elements
  are out of range, where the whole call was refused.
- The searches for passes in `Sidereon.Passes` and `Sidereon.Constellation` refuse a window
  that ends before it starts with `{:error, {:invalid_input, "end_time", "before start_time"}}`.
  They returned an empty list. A window with equal ends holds no pass, as before.
- Other searches and series refuse such a window too: the crossings and transits of the
  Moon in `Sidereon.Bodies`, `Sidereon.Astro.Almanac.lunar_solar_eclipses/2`, the series
  and passes of `Sidereon.GNSS.Geometry`, `sample/6` of `Sidereon.GNSS.SSR` and
  `Sidereon.GNSS.SBAS`, and `Sidereon.GNSS.BroadcastComparison.compare/4`. Swap the ends
  if the order was not meant. `Sidereon.EclipseSeason` takes a window with equal ends,
  which it refused, and gives the season under way at that instant.
  `Sidereon.EclipseSeason.constellation_seasons_serial/4` and
  `constellation_seasons_parallel/4` return `{:error, %SeasonError{}}` for a window that
  ends before it starts, also without satellites. They returned `{:ok, results}` with the
  error in the entry of each satellite, and `{:ok, []}` without satellites. Match the
  error of the call.
  `Sidereon.Astro.Almanac.lunar_solar_eclipses/2` and `lunar_solar_eclipses_jd/3` find no
  eclipse in a window with equal ends. They could return one whose maximum is at that
  instant.
- `Sidereon.GNSS.SP3.merge/2` refuses `:outlier_reject` with `combine: :mean` or
  `:median`, where it had no effect, with `{:error, {:invalid_option, :outlier_reject}}`.
  Leave it out, or state `combine: :precedence`.
- Solves from broadcast ephemeris take `:beidou_klobuchar`, the ionosphere coefficients of
  BeiDou, as those from SP3 products do. They returned
  `{:error, {:unsupported_option, :beidou_klobuchar}}`. Left out, BeiDou uses the
  coefficients of the navigation product, as before. In
  `Sidereon.GNSS.Positioning.solve_with_fallback/5` stated coefficients hold for the
  broadcast solve too. Every solve refuses stated coefficients without the ionosphere
  correction with `{:error, {:option_requires, :beidou_klobuchar, :ionosphere}}`, now also
  beside `ionosphere: false`, which ignored them.
- A Klobuchar set of eight zeros in a navigation file, in the header or a RINEX 4
  ionosphere frame, counts as not transmitted, for GPS, BeiDou, QZSS and NavIC. The latest
  earlier frame with coefficients gives the set, then the header, and otherwise it is `nil`.
  `Sidereon.GNSS.Broadcast.iono_corrections/1` and `iono_corrections_at/2` gave the zeros,
  and the solves took them, which stands for a fixed set of the year 2004. BeiDou takes the
  GPS coefficients there now, as over a file without its set. In the middle of the day this
  can move a position by half a metre. To get the old result, state the zeros in
  `:beidou_klobuchar`.
- A filter that is stated and empty is refused where leaving it out means all, so that a
  list that comes out empty does not look like a search without a result. Leave the option
  out, or state `nil`, for all.
  - `:systems` and `:satellites` of `Sidereon.GNSS.Geometry` return
    `{:error, {:invalid_option, key}}`. The series, passes and visible satellites were empty
    or counted none, and `dop/4` returned `{:error, :too_few_satellites}`.
  - `:codes` and `:satellites` of the RINEX and RTCM functions of `Sidereon.GNSS.SPP` return
    `{:error, {:invalid_option, key}}`. They gave no epochs or epochs without observations.
  - `:codes` of `pseudoranges/3`, `values/3`, `phases/3` and `cycle_slips/3` of
    `Sidereon.GNSS.RINEX.Observations` and of
    `Sidereon.GNSS.IonosphereFree.iono_free_from_obs/3` return
    `{:error, {:invalid_option, :codes}}`. The result was empty. The list of codes of one
    system may still be empty, with the meaning that each function documents.
  - `:weights` of an epoch of `Sidereon.GNSS.StaticPositioning.solve/3` returns
    `{:error, {:invalid_option, :weights}}`. An empty list gave the default weights.
  - `satellites: {:satellites, []}` of the searches of `Sidereon.GNSS.SatelliteEvents` returns
    an error of the kind `:invalid_option`. The report was empty.

### Fixed

- `Sidereon.GNSS.Ntrip`: a stream that reconnects no longer ends when the back-off grows
  beyond the largest float, with a large factor or after many attempts. The delay stays at
  its limit.

## [4.14.0] - 2026-12-27

### Added

- `:total_timeout_s` of every function that downloads limits the time for one address,
  over HTTP and FTP, with all its attempts, redirects and waits. `:timeout_s` alone does
  not end a download from which a part arrives now and then. The default is 15 minutes,
  and `:infinity` states no limit. A download that takes longer fails as a timeout,
  without another attempt. An `:http_client` or `:ftp_client` of the caller is not
  interrupted; the time is checked after each of its answers.
- `:orbit_residual_tolerance` of `Sidereon.GNSS.SatelliteEvents.sp3_orbit_events/2`: the
  hold-out tolerance that follows the orbit of the satellite, as in the continuity checks.
- The untested reasons `:tolerance_above_maximum` and `:no_orbit_limits`: spans in which
  `sp3_orbit_events/2` could not judge the hold-out residual.
- `Sidereon.GNSS.Distribution.describe_failure/1` names the failures of the plain fetches
  of `Sidereon.GNSS.Data` too, such as `{:not_found_on_archive, url}` and
  `{:network, reason}`. They were `"unclassified_failure"`.

### Changed

- The engine dependencies are `sidereon` 4.14.0, `sidereon-core` 4.14.0 and
  `trust-region-least-squares` 0.15.0.
- `sp3_orbit_events/2` judges the hold-out residual by `:orbit_residual_tolerance`, no
  longer by a flat 1 m. `:hold_out_tolerance_m` is `nil` by default; a stated value is used
  as a flat tolerance instead, and `hold_out_tolerance_m: nil` in a keyword list still
  leaves the check out. In the struct `orbit_residual_tolerance: nil` does so. For the
  nearly circular GNSS orbits the tolerance is lower than 1 m, so smaller discontinuities
  are found, and an event can begin and end a few samples farther out. A satellite without
  built-in orbit limits, such as one of SBAS or NavIC, is listed as untested, until limits
  are stated in `:orbit_residual_tolerance` or a flat tolerance in `:hold_out_tolerance_m`.
  At a spacing of 1800 s the interpolation error is too large for the check for most
  satellites, and those spans are listed as untested as well.
- `Sidereon.GNSS.Data.fetch_merged_sp3/3` does not ask a host again for the next center
  after it was unavailable (timeout, no connection, HTTP status 408, 429 or 5xx). The next
  center takes its product from the cache, or has the same failure as its attempt. Before,
  a merge waited for a dead archive once for each center.

### Fixed

- `sp3_orbit_events/2`: in products with a spacing of 900 s, the Galileo satellites E14 and
  E18 had maneuvers that never took place. Their orbits have an eccentricity of 0.16, and
  the interpolation alone leaves up to 20 m there. These spans are now listed as untested.
- The netrc file of the Earthdata login: in a malformed file the login of another host could
  be sent, for example after a password without a value. Such a file is refused: an unknown
  word in the place of a keyword, a missing value, a login or password stated twice in one
  entry, and a quote or a backslash at the end of a line. A line that begins with `#` is a
  comment, a word can stand in double quotes or have characters after a backslash, and of
  two entries for the login host the last one counts. A `default` entry after it replaced
  its login and password.
- An unreachable host or a failed TLS handshake is the transport kind `connection` in the
  `detail` of a failure. It was `other`.

## [4.13.1] - 2026-12-27

### Changed

- Two outputs contain the engine version and change with 4.13.1 for identical
  inputs: the scenario results (`engine_version` and, through it,
  `determinism_fingerprint`), and the default NTRIP `User-Agent`, now
  `sidereon/4.13.1`.
- The engine dependencies are `sidereon` 4.13.1, `sidereon-core` 4.13.1 and
  `trust-region-least-squares` 0.15.0.
- `Sidereon.SGP4.fit_tle/2` accepts a fraction of any sign and size in an epoch. It refused a
  fraction outside `[0, 1)`.

### Fixed

- `Sidereon.SGP4.fit_tle/2`: the epoch in the fitted TLE could be up to 12 hours off without an
  error. It was wrong when the whole part of the split Julian date of the fit epoch was neither a
  midnight (`.5`) nor a noon (`.0`): 6 hours early with `2461208.25`, 6 hours late with
  `2461208.75`, close to 12 hours just beside a midnight. The fit epoch is the time of a sample or
  the Julian date in `:epoch`. The OMM and the other elements were right, so SGP4 with that TLE
  gave positions for the wrong time. An affected fit shows it: `stats.tle_rms_position_km` was
  thousands of kilometers for a low orbit. The epoch is now right for every split.
- `Sidereon.GNSS.RINEX.Clock.clock_s/3` and `from_clock_points/2`: in UTC, a midnight after a leap
  second with a negative fraction, such as `(2457754.5, -0.25)`, was taken 1 s late, and rows in
  the right order could be refused. At the steps before 1972 the error was the size of the step.
  The time is now the same for every split.
- `Sidereon.GNSS.RINEX.Clock.to_rinex_string_with_policy/2`: with epochs at the nearest
  microsecond allowed, a UTC time in the last second before a step shorter than that second, in
  the years before 1972, is written as `23:59:59.x`. It was written as the midnight after it.
- `Sidereon.Conjunction.teme_to_gcrs_position_covariance/2` and the conjunction functions take a
  time less than a rounding error before a midnight, such as `(2461209.0, 0.49999999999999994)`,
  as that midnight. They refused it as out of range.

## [4.13.0] - 2026-12-26

### Changed

- Two outputs contain the engine version and change with 4.13.0 for identical
  inputs: the scenario results (`engine_version` and, through it,
  `determinism_fingerprint`), and the default NTRIP `User-Agent`, now
  `sidereon/4.13.0`.
- The engine dependencies are `sidereon` 4.13.0, `sidereon-core` 4.13.0 and
  `trust-region-least-squares` 0.15.0.
- A cache file that is there and cannot be read is `{:cache_read_failed, {:read, path, reason}}`
  in `Sidereon.GNSS.Data.fetch/2`, `fetch_dted/3`, `fetch_space_weather/1`,
  `fetch_celestrak_gp/3`, `fetch_constellation/3` and `fetch_navcen_constellation_status/1`.
  It was `{:cache_not_writable, {:read, path, reason}}`. `:cache_not_writable` is now only a
  cache that cannot be written. `Sidereon.GNSS.Distribution.describe_failure/1` names the new
  reason `"cache_read_failure"`; the old one was `"unclassified_failure"`.

### Fixed

- `Sidereon.GNSS.Data.fetch_merged_sp3/3`: a product that was committed to the cache, or
  found there, and then cannot be read is `{:cache_read_failed, filename}` and ends the
  fetch with either value of `:on_center_error`, as documented. It was a
  `:product_validation_failed` of the center, which `on_center_error: :record` listed as
  absent. A file that has changed since its checksum was verified is such a failure too.
- A delivered product that does not parse is a rejected attempt in the walk of its center.
  If an earlier source does not have the candidate, the walk goes on to the next one, as
  for any other wrong content. Before, the center ended there, and
  `verify_merge_report/1` could refuse the report if there was an earlier failure.
- A provenance sidecar or a marker of a missing terrain tile that cannot be read is a
  `:cache_read_failed`. It counted as missing: the result was `:offline_cache_miss` with
  `offline: true`, and a new download otherwise. A sidecar that is JSON but no object
  counts as missing; a list, a number or a text raised.
- An entry of the exact cache in the layout of earlier versions is no longer taken for
  missing if its path cannot be read.
- `fetch_space_weather/1`, `fetch_celestrak_gp/3`, `fetch_constellation/3` and
  `fetch_navcen_constellation_status/1` read a cached file once and return the content
  whose checksum they verified. They read it a second time after the check.
- `:omm` and `:omm_kvn` of `Sidereon.SGP4.fit_tle/2`: the epoch of a message made from
  fitted elements states a whole second if the split Julian date of the elements is the
  one nearest to that second. With a split from midnight it was up to 8 ps beside the
  second for one whole second in eight, and for half of those in the second before. The
  epoch is now the shortest decimal that stands for the split Julian date, or the nearest
  femtosecond where that takes more than 15 digits. SGP4 with a message read back from its
  text can change. Where the epoch has whole microseconds, the message gets the epoch
  split that python-sgp4 makes of it, less than a microsecond from the fitted one, and B\*
  as stated. With more digits it is read as a TLE, with B\* rounded to five digits.

## [4.12.0] - 2026-12-25

### Added

- `:outcome` in `Sidereon.GNSS.Distribution.SourceFailure`: how an attempt counts for the
  next source and the next candidate, `"not_published"`, `"offline_miss"`, `"retired"`,
  `"not_carried"`, `"unavailable"`, `"rejected"`, `"login_failed"` or `"cache_failed"`.
  Every attempt in an error, in the acquisition of a contributor and at an absent center
  has it. The record of the exact cache stays as it is.

### Changed

- Two outputs contain the engine version and change with 4.12.0 for identical
  inputs: the scenario results (`engine_version` and, through it,
  `determinism_fingerprint`), and the default NTRIP `User-Agent`, now
  `sidereon/4.12.0`.
- The engine dependencies are `sidereon` 4.12.0, `sidereon-core` 4.12.0 and
  `trust-region-least-squares` 0.15.0.
- `Sidereon.GNSS.Data.fetch_merged_sp3/3` and `fetch_ionex/3` with `:sources`: a rejected
  attempt (wrong checksum or content, refused redirect, final refusal of an FTP server, any
  other HTTP status except 410) no longer ends the walk of a center if an earlier source
  answered that it does not have the candidate, or with `:offline` its cache lacks it. The
  walk goes on to the next candidate and asks both sources there. An older product is
  returned with the failure in its attempts, and without one the first failure is the
  result. Before, the center lost the older products of the first source. A damaged cache
  entry is a `cache_read_failure` and ends the fetch as before.
- One login at NASA CDDIS serves a whole call of `fetch_merged_sp3/3`, `fetch_ionex/3`,
  `fetch/2` and `Sidereon.GNSS.Distribution.acquire/2`: its cookies are kept in memory for
  all centers, candidates and retries until the call ends. Before, every download logged in
  anew. A cookie ends at its `Max-Age` or `Expires`; before, only `Max-Age=0` was read.
- `Sidereon.GNSS.Data.merge_report_to_map/1` writes schema 6 of the merge report, in which
  every attempt has its `outcome`. Versions before 4.12.0 refuse it. `verify_merge_report/1`
  reads schemas 1 to 5 by their rules: in schema 5 every rejected attempt ends the walk and
  no attempt states an `outcome`.

## [4.11.0] - 2026-12-25

### Added

- `:source` in `Sidereon.GNSS.Data.AbsentCenter`: the source at which the failure in
  `:reason` happened, or `nil` if `:reason` is not a failure (`"no_candidate"`,
  `"catalog_unavailable"`, `"product_not_published"` and `"offline_cache_miss"`). With
  several sources the same reason can come from each of them.
- `:attempts` there: every attempt at the center in its order, in the form of the
  `acquisition.attempts` of a contributor. It has the attempts for all candidates, and
  with `:common_issue` for all issues asked for. The entries in
  `{:error, {:no_products, absent}}` and `{:error, {:no_common_issue, absent}}` have
  both fields too.

### Changed

- Two outputs contain the engine version and change with 4.11.0 for identical
  inputs: the scenario results (`engine_version` and, through it,
  `determinism_fingerprint`), and the default NTRIP `User-Agent`, now
  `sidereon/4.11.0`.
- The engine dependencies are `sidereon` 4.11.0, `sidereon-core` 4.11.0 and
  `trust-region-least-squares` 0.15.0.
- `Sidereon.GNSS.Data.merge_report_to_map/1` writes schema 5, with `source` and
  `attempts` in every absent center. **Version 4.10.0 and older refuse every new
  report.** This version still reads schemas 1 to 4 by their rules. In schema 5
  `verify_merge_report/1` checks that the reason of an absent center follows from its
  attempts.

### Fixed

- `sources: [:nasa_cddis]`, also with `:direct` before or after it, asks CDDIS for a
  product that has no address at the direct archive, such as `igs` before 2022-11-27.
  Version 4.10.0 did not ask any source for it, in `fetch/2` and in the fetches over
  several candidates.
- The `:url` of an absent center is the address of the attempt that `:reason` speaks of,
  or else that of the catalog at the same source. It is `nil` if that source does not
  carry the product (`"unsupported_distribution"`). In 4.10.0 it was the address at the
  direct archive for an attempt at CDDIS, for example for `:wum_nrt`. For a product
  without an address there it was an error tuple, which `verify_merge_report/1` refused
  and `Jason.encode!/1` could not write. In schema 5 `verify_merge_report/1` accepts a
  filename without an address for this reason only, and refuses an address that the
  attempt does not state.
- With `offline: true` a source without an address for the product fails with
  `"unsupported_distribution"`, as it does with network access. It was
  `"offline_cache_miss"` at CDDIS. If no listed source carries the product, this is now
  a failure: the default `on_center_error: :stop` ends an offline fetch over several
  centers that 4.10.0 went on with, as it does with network access.

## [4.10.0] - 2026-12-25

### Changed

- Two outputs contain the engine version and change with 4.10.0 for identical
  inputs: the scenario results (`engine_version` and, through it,
  `determinism_fingerprint`), and the default NTRIP `User-Agent`, now
  `sidereon/4.10.0`.
- The engine dependencies are `sidereon` 4.10.0, `sidereon-core` 4.10.0 and
  `trust-region-least-squares` 0.15.0.
- A fetch with several candidates and two sources
  (`Sidereon.GNSS.Data.fetch_merged_sp3/3` and `fetch_ionex/3` with `:sources`) goes on
  to the older candidate when one source does not have the newest one and the other
  source fails with its login, its connection or an HTTP status 408, 429 or 5xx. Until
  now this failure ended the fetch. The failed source is not asked again for this
  center. The failure is in the `attempts` of the contributor, without an entry for the
  later candidates; `fetch_ionex/3`, which has no report, logs a warning. The first
  failure is the result if no candidate gives a product, and if every source that was
  asked failed. **A caller who took the error as the sign of a broken login has to read
  the attempts.** `fetch/2` and `Sidereon.GNSS.Distribution.acquire/2` are unchanged.
- With `:common_issue` such a center is without the issue and stays in the search, and
  the `attempts` of a contributor have those of the newer issues it was asked for.
- `reason` of an absent center (`Sidereon.GNSS.Data.AbsentCenter`) is the name that an
  attempt has for the same failure: `"transport_failure"` with the kind such as
  `"timeout"` in `detail`, `"authentication_failed"`, `"retired_endpoint"` and so on.
  **`"unclassified"`, which stood for all of these, is no longer written.** A failure that
  no name describes is `"unclassified_failure"`. A center with several candidates states
  the failure that ended its walk, or else the first failure, with its candidate.
- **A failure of the own cache (`:cache_read_failed`, `:cache_write_failed`, also a lock
  that was not free in time) ends the fetch with `on_center_error: :record` too.** It says
  nothing about the center.
- `Sidereon.GNSS.Data.merge_report_to_map/1` writes schema 4: the names above, and `detail`
  for a `transport_failure` and an `http_client_failure`. **Versions up to 4.9.0 refuse schema 4.** Records of schema 1
  to 3 are read as before.
- A source without a cataloged location for the product is an `:unsupported_distribution`
  in the attempts, as `"unsupported_distribution"` in reports, and no longer unclassified.
  With `on_center_error: :record` a center that no listed source carries is recorded with
  this reason.
- A netrc file without an entry for the Earthdata login host is `:authentication_required`
  instead of `:authentication_failed`, and neither error has a status when no request was
  made: `nil` instead of 0.

### Fixed

- The FTP reply 550 stands for a missing file or folder only as the answer to the command
  that names it (`RETR`, `LIST`). At the greeting, the login, the type, the passive mode
  and after the data it is a refusal, `{:transport, :ftp_perm, url}` of an exact fetch.
  Until now a server that refused the login with 550 looked like one without the product,
  and an older product was fetched.
- With `:common_issue` and `on_center_error: :record` an absent center states the failure
  that took it out of the search. If the center did not have the selected issue and failed
  at an older one, it was listed as `"product_not_published"` and the failure was nowhere
  in the report.
- An absent center whose second source failed names the address of that source, not that
  of the first.

### Added

- `Sidereon.GNSS.Distribution.describe_failure/1` gives the name, the detail, the address
  (without user, password and query) and the HTTP status of an error reason, with the
  names that reports use.
- `:detail` of a transport failure and of a failed `:http_client` in the attempts of a fetch
  (`Sidereon.GNSS.Distribution.SourceFailure`): its kind.
- `:report` in every SP3 continuity verdict
  (`Sidereon.GNSS.SP3.continuity_verdict/4` and `merge_continuity_verdict/3`): the
  whole report of the same check, as `check_continuity/2` and `report.continuity` of a
  merge have it. A caller who also wants the counts, `:attested?` and every sample that
  was not judged does not run the check again. `:all_defects` and `:all_splices` stay.
- `:influencing_untested` in every SP3 continuity verdict, the name beside
  `:influencing_defects` and `:influencing_splices`. `:untested_influencing` has the
  same content. It is the former name and goes with the next major version.

### Documentation

- `Sidereon.GNSS.SP3.merge/2`, `:orbit_residual_tolerance` and the data acquisition
  guide describe products that alternate between a center with a coarser and one with a
  finer spacing: which order needs no setting, and which `:base_m` serves for the other,
  with its price. The example of the guide lists the finer centers first.

## [4.9.0] - 2026-12-24

### Changed

- Two outputs contain the engine version and change with 4.9.0 for identical
  inputs: the scenario results (`engine_version` and, through it,
  `determinism_fingerprint`), and the default NTRIP `User-Agent`, now
  `sidereon/4.9.0`.
- The engine dependencies are `sidereon` 4.9.0, `sidereon-core` 4.9.0 and
  `trust-region-least-squares` 0.15.0.
- The continuity checks choose the built-in orbit limits of a Galileo satellite by the
  orbit its samples show, not by its number alone. If the samples of E14 or E18 show one
  orbit without published limits, no sample passes, and those without a finding are
  untested with the reason `:no_orbit_limits`.
- The largest eccentricity in the limits of the eccentric orbits of E14 and E18 goes by
  the date: 0.17 until the end of 2026, as before, 0.176 until the end of November 2027,
  and 0.21 from then on. From December 2027 both are judged at 300 s and no longer at
  600 s.
- The error texts for a missing issue are "no issue at or before target" and "no
  available issue at or before target"; they named ultra-rapid issues. The error codes
  are unchanged.

### Fixed

- The documentation of `:common_issue`, `Sidereon.GNSS.Data.ops_ultra_sp3/3`,
  `sp3_content_start_convention/3` and the issue functions of
  `Sidereon.GNSS.Data.Catalog` named only ultra-rapid centers. Every center whose
  catalog entry lists issues takes part, the near-real-time center `wum_nrt` with its
  hourly issues included. Which centers are asked is unchanged.
- `Sidereon.GNSS.Data.verify_merge_report/1` refused every report with the center
  `wum_nrt`, whether it took part or was absent, because the center's archive is an
  FTP server and its products are near-real-time. The address of such a center is now
  compared with the address in the catalog. A report that names another scheme, host
  or path for it is still refused, and so is an FTP address of any other center.
- `Sidereon.GNSS.Data.verify_merge_report/1` decides on every stored report as the
  Python package does. It now refuses
  - an `http` or `https` address with upper case in scheme or host, an empty user, an
    empty or impossible port, a tab or a line break,
  - an original address of a daily center that is not the catalog's for the product at
    its source, as it did for the centers with separate issues, and an address for a
    local file or for bytes in memory,
  - an archive compression of a daily center that is not the catalog's,
  - the issue `nil` for "0000" of a center with separate issues, and "0000" for a daily
    center, which has none.

  It accepts a product of a center with separate issues from a local file or from
  bytes in memory, and the compression `unix_compress` of such a product. The reports
  that earlier versions write are accepted as before, those with the address that the
  catalog had for `cod` before 0.33.0 included, with one exception: a stored report
  whose final address has a host in upper case or a tab, which 4.7.0 could write after
  a redirect to such an address, is refused now. A refusal names `:original_url`,
  `:compression` or `:distribution_source` where it named `:catalog`.
- Downloads from the FTP archive of the center `wum_nrt`, and `Sidereon.GNSS.FtpClient`:
  - The data connection goes to the address of the control connection. It went to the
    host that the server named in its passive reply, so a server could send the client
    to any machine.
  - A reply of 500 or more is not tried again; the error of an exact fetch is
    `{:transport, :ftp_perm, url}`. A 550 to a command is still a product that is not
    published. A 550 as the greeting is a refusal like the others.
  - A data connection that is reset is an error. It counted as the end of the data.
  - A passive reply with an impossible port or without numbers is an error. It ended the
    calling process.
  - A listing stops at the size limit while it is read, a reply line of more than 8 KiB
    or a reply of more than 64 KiB is refused, and so is a path or name with a line break.
    The timeout holds for a whole reply; it held for each of its lines.
  - `Sidereon.GNSS.Data.publication_status/3` takes an empty FTP listing as a folder in
    which nothing is published and asks for the week before. FTP servers answer so for
    a folder that does not exist yet; the result was `:unreachable`.
  - A 2xx reply before the start of the transfer is accepted, and a listing is asked for
    as text.
  - The error kind of an exact fetch is `:timeout` for a server that stays silent and
    `:connection` for the other failures that are tried again. It was `:other`.
  - The password of the anonymous login is `anonymous@`.

## [4.8.0] - 2026-12-24

### Added

- Fetches from an ordered list of sources: `:sources`, a list of `:direct` and
  `:nasa_cddis`, on `Sidereon.GNSS.Data.fetch/2`, `fetch_ionex/3` and
  `fetch_merged_sp3/3` with its file variants. The next source is asked after one
  that does not have the product, does not carry it, has withdrawn it or cannot be
  used now. A failed check of the bytes, a failed login, a refused redirect and a
  failed cache write end the fetch. The attempts in a merge report name the source
  they were made at, and `verify_merge_report/1` accepts contributors from CDDIS.
- `:on_center_error` on `Sidereon.GNSS.Data.fetch_merged_sp3/3`: `:record` lists a
  center whose fetch failed in `:absent` of the report and goes on with the others.
  The default `:stop` ends the fetch, as before.
- `:common_issue` on `Sidereon.GNSS.Data.fetch_merged_sp3/3`: `:all` or a number of
  centers takes the products of the ultra-rapid centers from the newest issue that
  all, or that many, of them have. Without such an issue the result is
  `{:error, {:no_common_issue, absent}}`.
- `Sidereon.GNSS.Distribution.cache_path/3` and `cache_layout_root/1` return where
  the exact product cache keeps an identity's entry.
- `:hard_body_radius_m` on `Sidereon.CCSDS.CDM.to_collision_params/2`.
- `Sidereon.GNSS.Data.prune_exact_cache/1` removes entries of the exact product cache
  by age and total size, and reports what it did. `dry_run: true` only reports.
- `:replace_entry` and `:replace_unreadable` on
  `Sidereon.GNSS.ExactCache.open_single_flight/4` count an entry the caller refuses, or
  one that cannot be read, as a miss. `wait_timeout_ms: 0` makes one attempt.
- `:coarse_search`, `:max_pdop`, `:max_gdop`, `:min_plausible_radius_m`,
  `:max_plausible_radius_m` and `:max_converged_residual_rms_m` on every pseudorange
  solve but `solve_rtklib/4`: the Doppler, placement, fallback, static, differential,
  exclusion and SBAS solves too. `:spp_policy` states them for the code solves that start
  a precise point solve.
- `extrapolated_sats` in the results of the pseudorange, static and velocity solves and of
  the precise point solves names the satellites whose state lay outside the records of the
  precise product.
- `:extrapolate` on the functions that read a state of a precise product or predict from
  one. See the change of their default below.
- `:min_ambiguity_epochs` on the RTK arc solves, `:wide_lane_options` and `:cycle_slip` on
  the wide-lane RINEX solve, and `:elevations` on
  `Sidereon.GNSS.RTK.double_differences/3`, which then takes the highest satellite of each
  system as the reference.
- `:subproblem`, `:minpack_lmpar` or `:scipy`, on `Sidereon.SGP4.fit_tle/2`,
  `Sidereon.GNSS.BroadcastFit.fit_broadcast_ephemeris/4`,
  `Sidereon.GeodeticTimeSeries.fit_trajectory/3`,
  `Sidereon.GNSS.StaticPositioning.solve/3` and
  `Sidereon.SourceLocalization.locate_source/4`.
- `:orbit_residual_tolerance` on the continuity checks of `Sidereon.GNSS.SP3`, and in their
  reports `:untested`, the samples that were not judged, with the reason for each.
- `coarse_undulation/2`, `coarse_undulations/1`, `coarse_undulations_deg/1`,
  `coarse_orthometric_height_m/3` and `coarse_ellipsoidal_height_m/3` in `Sidereon.Geoid`
  read the built-in 30-degree grid.

### Changed

- Two outputs contain the engine version and change with 4.8.0 for identical
  inputs: the scenario results (`engine_version` and, through it,
  `determinism_fingerprint`), and the default NTRIP `User-Agent`, now
  `sidereon/4.8.0`.
- The engine dependencies are `sidereon` 4.8.0, `sidereon-core` 4.8.0 and
  `trust-region-least-squares` 0.15.0.
- Options that are not stated take the default of `sidereon-core`. Where this
  package had a default of its own, or the default of the core was not the best
  choice, results of calls without the option change. The old value stays available
  as a stated option:

  | Option | 4.7.0 | now |
  |---|---|---|
  | `:opsmode` of every function that takes elements | `:afspc` in some, `:improved` in others | `:improved` |
  | `:max_exclusions` of the RTK residual validation | `1` | `0` |
  | `:tolerance` of `Sidereon.Propagator.propagate/3` | `1.0e-12` | `1.0e-9` km absolute, `1.0e-12` relative |
  | `:abs_tol`, `:initial_step`, `:max_step`, `:max_steps` of `propagate_covariance/4` | `1.0e-12`, `1.0`, `300.0`, `100_000` | `1.0e-9`, `60.0`, `3600.0`, `1_000_000` |
  | `:min_elevation` of `Sidereon.Constellation.visible_from/4` | `10.0` | `0.0` |
  | `:method` of the collision probability | `:equal_area` | `:alfano_2005` |
  | `:force_model` of the decay estimate | `:twobody` | `:j2` |
  | `:step_seconds` of `Sidereon.Bodies.find_moon_elevation_crossings/4` and `find_moon_transits/4` | `600.0` | `300.0` |
  | `:apply_troposphere` of the functions that solve wide-lane and ionosphere-free RTK arcs | `false` | `true` |
  | `:sagnac` and `:partial_min_ambiguities` of the moving baseline | `false`, `0` | `true`, `4` |
  | `:troposphere_model` of the receiver solves | `:rtklib` | `:saastamoinen_niell` |
  | weather of a pseudorange solve with `:saastamoinen_niell` and of a precise point solve that state none | standard atmosphere at sea level | standard atmosphere at the height of the receiver; state `pressure_hpa: 1013.25, temperature_k: 288.15, relative_humidity: 0.5` for the former |
  | `:ionosphere` of `Sidereon.GNSS.SBAS.solve_broadcast/6` and `solve_broadcast_at_exact_epoch/7` | `true` | `true` with `:sbas_iono_grid` or a usable grid in the store, `false` without |
  | `:earth_rotation` of `solve_with_doppler/5` | `:rtklib_resdop` | `:range_derivative` |
  | `:selection_policy` of `Sidereon.GNSS.Broadcast` | `:rtklib_nearest_reference` | `:latest_usable` |
  | `:variance_model` of the SBAS ionosphere | `:rtklib_age_scaled` | `:do229` |
  | `:subproblem` of `Sidereon.LeastSquares` | `:scipy` | `:minpack_lmpar` |
  | `:cycle_slip` of the preprocessing of the RTK arcs and of `Sidereon.GNSS.RTK.WideLaneArcConfig`, also where it is `nil` | none | `:split_arc`; `false` for none |
  | `:min_epochs`, `:tolerance_cycles`, `:skip_short_fragments` of the wide-lane arcs | required, required, `false` | `10`, `0.5`, `true` |
  | `:cycle_slip`, `:min_epochs`, `:skip_short_fragments` of `Sidereon.GNSS.RTK.solve_wide_lane_fixed_rinex_rtk_baseline/5` | fixed at `[policy: :drop_satellite]`, `2`, `false` | `:split_arc`, `10`, `true` |
  | `dynamics`, `glonass_ambiguity_mode` of `Sidereon.GNSS.RTK.RtklibRelpos` | `true`, `:fix_and_hold` | `false`, `:off` |
  | `:missing_lod`, `:missing_celestial_pole` of the EOP conversions | `:zero` | `:keep` |
  | Earth figure of the shadow in eclipse seasons | sphere | WGS84 ellipsoid |
  | terms of the Eckstein-Hechler theory | `:orekit` | `:published` |
  | residual tolerance of the SP3 continuity checks | 1 m for every sample | follows the orbit |
  | wait for the lock of a cache entry | 30 seconds | 30 minutes |
  | `:timeout` of `Sidereon.GNSS.FtpClient.open/2` | 5 seconds | 30 seconds |
  | troposphere of the code solves that start `solve_ppp_auto_init_float/3` and `solve_ppp_auto_init_fixed/3` | off | that of the solve |
  | catalog and element set number of a fitted TLE | `99999`, `1` | `0`, `999` |
  | `:parallel` of the batch functions | `false` | `true`, with the same results |
  | redirects of a download | at most 5 | at most 8 |
- The functions that read a state of a precise product, and the predictions of
  `Sidereon.GNSS.Observables` from one, refuse an epoch before the first or after the
  last record of the satellite; a batch reports it as a gap. They extrapolated by up to
  900 seconds without a sign of it, with errors that can reach decimetres. State
  `extrapolate: true` for the former results. The solves still extrapolate and name the
  satellites in `extrapolated_sats`.
- The standard atmosphere at the height of the receiver, which a precise point solve
  without stated weather takes now, moves the height of a station at 956 m from -0.96 m
  to 0.09 m off with a fixed troposphere, and from -31 mm to -19 mm off with an estimated
  zenith delay.
- The integer-fixed precise point solves refuse `estimate_residual_ionosphere: true` with
  `{:error, {:unsupported_option, :estimate_residual_ionosphere}}`, and
  `Sidereon.GNSS.PrecisePositioning.solve_ppp_fixed/4` refuses a float solution that
  estimated these delays with `{:error, {:invalid_field, :residual_ionosphere_m}}`. A
  common shift of the delays and the ambiguities leaves the observations unchanged, so the
  ambiguities are not integers.
- The nonlinear fits and solves take the trust-region step of MINPACK instead of SciPy's.
  The minimum is the same and the last digits differ: a position by up to 8e-9 m, or
  0.6 mm with robust weights, and the TLE fit of a geostationary orbit by up to 1 m.
- `Sidereon.LeastSquares` returns `{:error, {:out_of_range, number}}` for a cost beyond the
  range of a double with every option. The solves without `:subproblem` and `:diff_step`
  returned a result with the cost `:infinity`.
- Every pseudorange solve refuses a fix outside the default limits: a geocentric radius
  from 6,344,752 m to 8,378,137 m, a residual RMS up to 10 km and geometry of full rank.
  Several solves returned such a fix. To take any fix, state limits that are as wide as
  they can be: `min_plausible_radius_m: 2.3e-308`, and `1.7e308` for the other two.
- An integrator setting that the running method does not read is refused where it differs
  from the default: `:rel_tol` and `:initial_step` with DP853, which is also the automatic
  choice, and `:abs_tol`, `:rel_tol`, `:min_step` and `:max_step` with RK4. They had no
  effect. Leave the setting out, or state `integrator: :dp54`, which reads all of them.
  `Sidereon.Propagator.propagate/3` and the orbit fits return this refusal as
  `{:error, {:invalid_input, reason}}`. `:tolerance` sets the relative tolerance only with
  DP54.
- The orbit fits that state no integrator run DP853, as `Sidereon.Propagator` does, instead
  of DP54. On one-day GPS arcs the state moves by at most 0.3 mm.
- A blank length of day, `dX` or `dY` of an EOP file is `nil` instead of `0.0`. IERS files
  leave them blank in predicted rows. `Sidereon.Iers2010EarthOrientationProvider` takes a
  missing length of day from the daily UT1-UTC values and refuses epochs next to a row
  without `dX` and `dY`. State `:zero` for the former results or `:skip_row` to leave such
  rows out.
- The continuity checks of `Sidereon.GNSS.SP3` judge each sample against the largest error
  that the interpolation of its orbit can have there. `:attested?` is `true` only when no
  sample was left unjudged; before, a product of which nothing was judged was attested. A
  window that rests on a sample that was not judged is refused.
- `glonass_ambiguity_mode: :off` of `Sidereon.GNSS.RTK.RtklibRelpos` leaves the GLONASS
  ambiguities float. It resolved them as `:on` does; state `:on` for the former results.
- The static RTK solves over an arc go on through an epoch with fewer than three double
  differences. Such an epoch could end the solve as singular geometry.
- A wide-lane solve with `skip_short_fragments: true` in which every part is too short
  returns the error `too_few_wide_lane_epochs` with the count and the minimum, instead
  of `no_epochs`.
- Atmospheric drag has a density where the temperature of NRLMSISE-00 leaves its range, at
  high latitudes near 110 km for a daily `Ap` above about 200. The density fell towards
  zero there, or the propagation ended with an error.
- The lighting ratio with the Earth and Moon terms of Orekit is never below 0.
- With `:split_arc`, a part of a single epoch that a cycle slip or a gap has cut off is left
  out unless an epoch needs it. `min_ambiguity_epochs: 1` keeps every part.
- An active `UNUSUFN` notice makes a satellite unusable in
  `Sidereon.GNSS.Constellation.parse_navcen_html/1`, and a forecast no longer does.
- `:retries` of the downloads counts the first request and is at most 32. A larger number
  is `{:error, {:invalid_option, :retries}}`.
- `Sidereon.GNSS.Data.fetch_merged_sp3/3` checks the options of the merge, the continuity
  options included, before the first request.
- `Sidereon.GNSS.ExactCache.open_single_flight/4` waits in the calling process and holds no
  scheduler.
- A coarse search takes at most 10,000 seeds.
- `Sidereon.GNSS.SP3.epochs_j2000_seconds/1` gives a record in an inserted leap second the
  count of the same fraction of the second after it. It dropped the fraction.
- `Sidereon.CCSDS.CDM.to_collision_params/2` returns `{:ok, params}` or an error
  instead of the bare map. A message without a hard-body radius took 15 m; now it is
  `{:error, :missing_hard_body_radius}` unless the caller states a radius.
- `dense_output: true` does not change the integrator. The automatic selection ran
  DP54 for it and now stays DP853, which returns its accepted steps and no
  interpolant; state `integrator: :dp54` for the interpolant.
- Numeric fields of the option structs that have a default in `sidereon-core` are
  `nil` until they are stated, for example in `Sidereon.GNSS.RTK.FloatOptions`,
  `Sidereon.TerrainHorizon.HorizonMaskOptions` and
  `Sidereon.GeodeticTimeSeries.MidasOptions`. Their documentation states the values.
  The fields of `Sidereon.GNSS.Ionosphere.SlantPolicy` are too; its functions return
  a policy with every field set. So are those of
  `Sidereon.EOP.FinalsConversionOptions`, `Sidereon.EOP.C04ConversionOptions` and,
  but for `:precision`, `Sidereon.GNSS.Time.Iso8601.FormatOptions`.
- The upper limits of `:huber_max_iter` and of the other robust options are gone. An
  integer that is too large for the core is still returned as an error.
- `Sidereon.Geoid` lookups without a grid read the EGM96 1-degree grid. The 30-degree grid
  they read before differs from it by 20 m RMS and is read by the `coarse_` functions.
- An address, a redirect and the credentials of a download are checked by
  `sidereon-core`. A redirect from CDDIS or Earthdata Login to `http` on one of these
  two hosts is followed over `https`; it was refused before. The downloads of
  `Sidereon.GNSS.Data` follow a redirect within the same host.
- `Sidereon.GNSS.Distribution.validate_exact_product_set/2`: an expected identity
  without a format version now accepts the one available identity that is equal in
  every other field. Such a set was refused before.
- A request with, or without, a format version finds the cache entry of the same
  product that was fetched without, or with, it.
- Epochs convert through the time functions of `sidereon-core`. A split Julian date
  with a part outside its normal range carries over instead of losing a second, a
  second just below 60 that rounds up is the next minute, and the day of year of a
  TLE can differ in its last bits.

### Fixed

- Every function with options checks their names. An option that is unknown,
  misspelled or belongs to another function was ignored; it is
  `{:error, {:invalid_option, key}}` now, or an `ArgumentError` from a function that
  has no error result, such as `Sidereon.GNSS.SBAS.new/1`. The names inside nested
  options and configurations of `Sidereon.GNSS.RTK`, `Sidereon.GNSS.Fusion`,
  `Sidereon.GNSS.PrecisePositioning` and `Sidereon.GeodeticTimeSeries` are checked
  too, and those of `:reconnect` of `Sidereon.GNSS.Ntrip` and `:metadata` of
  `Sidereon.SGP4.fit_tle/2`. An option of a related solve that the function cannot
  take is `{:error, {:unsupported_option, key}}`. `Sidereon.GNSS.Data.acquire/2`
  handed an unknown option on to the function in `:http_client`; it is refused now.
- An option that is `nil` is not stated, in every function, in the options of an
  epoch and in options nested in another. The exceptions are the checks that `nil`
  switches off: `:orbit_class`, `:residual_tolerance_m` and `:orbit_residual_tolerance` of
  the continuity check of `Sidereon.GNSS.SP3`, and `:product_disagreement_bound_m`, `:hold_out_tolerance_m`
  and `:gap_fit` of `Sidereon.GNSS.SatelliteEvents.sp3_orbit_events/2`. An empty list
  of GLONASS channels is not stated either; it was refused.
- An empty list of satellites or systems selects none of them. Only `nil`, or leaving
  the option out, selects all. An empty list selected all with
  - `:systems` of `Sidereon.GNSS.Geometry.visible/4`, `dop/4`, `dop_series/5`,
    `visibility_series/5` and `passes/5`; `dop/4` now returns
    `{:error, :too_few_satellites}`, `visibility_series/5` counts of 0, and the others
    an empty list;
  - `:satellites` of `Sidereon.GNSS.SPP.spp_inputs_from_rinex_obs/3` and
    `solve_spp_from_rinex_obs/3`, which now return `{:ok, []}`;
  - `:codes` of `pseudoranges/3`, `values/3`, `cycle_slips/3` and `phases/3` of
    `Sidereon.GNSS.RINEX.Observations` and of the solves from RINEX. `codes: %{}` and
    `codes: []` give no rows. A system with an empty list of codes still means all of its
    codes in `values/3`, `cycle_slips/3` and `phases/3`. In `pseudoranges/3` and the
    solves the list is an order of preference, and an empty one still leaves the system
    out.
- A `:satellites` option of `Sidereon.GNSS.SatelliteEvents` that is no selection, such as
  a bare list, is a `SatelliteEventError` in every function. All but `sp3_orbit_events/2`
  raised `FunctionClauseError`.
- A required setting of the RTK solves that is missing or `nil` is
  `{:error, {:missing_field, key}}`. A missing one raised `KeyError`.
  `:apply_troposphere` of an ionosphere-free arc given as a map is `true` when it is not
  stated, as in the struct.
- An integer outside the range of the core is a tagged error. It raised in the options
  and arguments of `Sidereon.Propagator.propagate/3`, the events and positions of
  `Sidereon.Bodies`, `Sidereon.Collision.probability/2`, `Sidereon.Ephemeris`,
  `Sidereon.GNSS.Time`, `Sidereon.Geoid.undulation/2`,
  `Sidereon.GNSS.Staleness.Policy`, `Sidereon.GNSS.QC.pseudorange_variance/2` and
  `:coarse_search` of `Sidereon.GNSS.Positioning.solve_batch/3`.
- A stated integrator, tolerance or step limit takes effect on its own. A call that
  states one can return other numbers than before, or be refused where the stated
  settings do not converge or are not valid:
  - `Sidereon.Drag.estimate_decay/3` with `integrator: :dp54` and no `:method` runs
    DP54; it ran DP853.
  - The orbit fits with a tolerance or a step limit in `:integrator_options` change
    only that setting; the others were replaced as well.
  - The orbit fits with `integrator: :dp54` run DP54 unless `:integrator_options`
    name another method; the default of the estimator ran before.
  - `:abs_tol`, `:rel_tol` and `:tolerance` beside `:integrator_options` were ignored.
  - `Sidereon.Propagator.propagate/3` takes `:integrator`, `:abs_tol`, `:rel_tol`,
    `:initial_step`, `:min_step`, `:max_step` and `:max_steps`, and `propagate_state/3`
    and `propagate_to_with_context/3` take the tolerances and step limits beside
    `:integrator`. All of them were ignored. `:tolerance` sets both tolerances.
  - A force that `propagate/3` does not know is refused, and `:twobody_j2` and the Earth
    radiation pressure take effect. It left all of them out of the force model.
  - `propagate/3` and `propagate_covariance/4` refuse `:mu_km3_s2` and `:force_model`,
    which had no effect.
- Results of the core that are infinite or not defined made the call fail. They are
  now returned as `:infinity` and `nil`:
  - `Sidereon.ClockStability.fit_power_law_noise/3` failed unless the clock had all
    five noise types. The coefficient of a type it does not have is `nil`.
  - `Sidereon.GeodeticTimeSeries.detect_steps/2` failed for a step between samples
    without scatter, whose `score` is `:infinity`.
  - `Sidereon.OrbitalElements.rv2coe/3` and `Sidereon.Astro.Equinoctial.mee2coe/1`
    failed for a parabola. The semi-major axis `a` is `:infinity`, and the functions
    that take classical elements accept it.
  - The `condition_number` and `gdop` of a singular geometry in the orbit and
    trajectory fits are `:infinity`.
- Solves returned a result although a stated limit or start search was not read. The
  options are `:max_pdop`, `:max_gdop`, `:min_plausible_radius_m`,
  `:max_plausible_radius_m`, `:max_converged_residual_rms_m` and `:coarse_search`:
  - `Sidereon.GNSS.Positioning.solve_batch/3` applies them, `:huber`, `:robust` and
    `:with_geodetic` in the options of an epoch, for that epoch. `:parallel` there is
    refused.
  - `Sidereon.GNSS.DGNSS.position/6`, `Sidereon.GNSS.StaticPositioning.solve/3` and
    `Sidereon.GNSS.Positioning.solve_with_fallback/5` apply them, and refuse `:robust` with
    `{:error, {:unsupported_option, :robust}}`. `solve_rtklib/4` refuses them, `:huber` and
    `:robust` as `:invalid_input`.
  - `Sidereon.GNSS.QC.fde/4` and `robust_fde/4` apply `:coarse_search`, as they did the
    limits.
  - `Sidereon.GNSS.SPP.solve_spp_from_rinex_obs/3` takes `:coarse_search`.
  - `Sidereon.GNSS.SBAS.solve_broadcast/6` and `solve_broadcast_at_exact_epoch/7` take
    the radius and residual limits, which they refused.
- An option of one epoch of `Sidereon.GNSS.StaticPositioning.solve/3` that holds for
  the whole solve, such as `:with_geodetic`, `:troposphere_model` or `:huber`, was not
  read. The solve takes it from the epochs when it does not state one itself, and
  refuses values that differ. The model of a correction that an epoch does not apply
  does not count.
- `Sidereon.GNSS.Positioning.solve_with_fallback/5` applies `:huber` and its settings
  on the precise and on the broadcast path. It ignored them.
- `robust: true` of `Sidereon.GNSS.QC.fde/4` runs the reweighted exclusion solve of
  `robust_fde/4`. It was ignored.
- `:huber_k` and the other settings of the reweighting without `:huber` or `:robust`,
  and those of the exclusion without `:robust`, are refused by every pseudorange
  solve unless they state the default. Some of them ignored the settings.
- `robust: true` with both `:unsafe_unit_weights` and `:weights` is
  `{:error, {:incompatible_options, [:unsafe_unit_weights, :weights]}}`. It solved
  with the weights.
- `:glonass_channels` takes effect in `Sidereon.GNSS.QC.fde/4` and `robust_fde/4` and
  with `robust: true` in `Sidereon.GNSS.Positioning`, which did not read it.
- An option that cannot apply with the others stated had no effect and is refused by
  its name, with `{:error, {:invalid_option, key}}` or, where the function never uses
  it, `{:error, {:unsupported_option, key}}`. The default of the option, a value that
  agrees with what happens anyway and `nil` are accepted:
  - `nequick_g_arithmetic: :fast` without NeQuick-G, and the surface values with
    `troposphere_model: :rtklib`;
  - in the precise point solves `:ztd_tolerance_m` without the estimate it belongs to,
    and the options of the code solve beside `:initial_guess`;
  - in the static RTK solves the priors and the settings of the sequential update, and
    with `enable_carrier_rtk: false` the options of the carrier path;
  - a loss scale with the linear loss, and `:velocity_weight_s` with
    `use_velocity: false`;
  - `:cn0` with the elevation model, `:cn0_scale` with it where no entry has a C/N0 of
    its own, and the settings of the variance model without weight entries;
  - the coefficients of another ionosphere model beside `:sbas_iono_grid`;
  - the carriers of `Sidereon.GNSS.Velocity.solve/5` with range rates;
  - `:polar_motion` of `Sidereon.Astro.Observe.observe/4`;
  - `precedence_scope: :satellite_arc` of `Sidereon.GNSS.SP3.merge/2` without
    `combine: :precedence`;
  - `:cacertfile` of the NTRIP functions without `:tls`, and `:mountpoint` and an
    unused `:http_client` of `Sidereon.GNSS.Ntrip.sourcetable/2`.
- The data and the model of a correction that is off had no effect, except in the solves
  of `Sidereon.GNSS.SBAS`, which corrected the ionosphere with stated coefficients also
  without `ionosphere: true`; state it there. Without a stated
  switch they are refused with `{:error, {:option_requires, key, switch}}`; with the
  correction stated to be off, such as `ionosphere: false`, they may stay in place.
  These are, for `:ionosphere`, the coefficients, `:sbas_iono_grid`,
  `:galileo_ionosphere` and `:nequick_g_arithmetic` of the pseudorange solves and
  `:carrier_hz` of the predictions with media; for `:troposphere`, the surface values,
  `:troposphere_model`, `:tropo_mapping` and `:mapping`; and `:spp_met` for
  `:spp_troposphere`. An epoch that switches a correction off does not take the
  settings of the whole call for it. The surface values have no default, so `1013.25`,
  `288.15` and `0.5` are refused there like any others, and so they are with
  `troposphere_model: :rtklib`.
- `:pressure_hpa`, `:temperature_k` and `:relative_humidity` are stated together or not
  at all, in the solves, the precise point solves and the predictions with media. One or
  two of them return `{:error, {:missing_field, key}}`; the rest was filled with the
  values at sea level. Zero for all three is refused, as before; the solves return
  `{:error, {:invalid_option, :pressure_hpa}}` for it.
- A solar radiation pressure model that states `shadow_function: :conical` and
  `moon_eclipse_enabled: true` is refused where it is used. The conical shadow left
  the Moon out.
- `Sidereon.Lambert.solve/7` refuses a direction of energy other than `0` without
  revolutions, with `{:error, {:energy_without_revolutions, message}}`. It had no
  effect.
- `:galileo_ionosphere` of a solve with an SP3 product, and the atmospheric corrections
  of `Sidereon.GNSS.DGNSS.position/6`, which never applies them, are refused. They had
  no effect.
- The RTK solves from RINEX observations take a setting directly or in `:arc_options`;
  one of the two was ignored. Two different values are refused.
- `Sidereon.GNSS.RTK.solve_static_arc/2` applies the tolerances and the iteration limit
  stated for the fixed solve.
- `:integer_search_radius_cycles` and `:integer_candidate_limit` of
  `Sidereon.GNSS.PrecisePositioning.solve_fixed_epochs/3` had no effect. A call that
  states one returns `{:error, {:unsupported_option, key, :lambda_search}}`; it
  succeeded before.
- The float precise point solves with `estimate_residual_ionosphere: true` hold the sum of
  the estimated delays at zero for the arcs that share epochs. Nothing determined their
  common shift before: the clocks depended on the start and were up to 8 km off in a
  solution marked as converged, or the solve ended as singular geometry. The position is
  the same to 0.1 mm where the arc determines it. The variance factor counts one more
  degree of freedom.
- The default pass search (`time_tolerance_seconds: 0.0`) of `Sidereon.Passes` and
  `Sidereon.Constellation` finds dips below the mask, and short passes, that lie between
  its samples. It gave two passes as one, or left out a pass that ended before another
  one still open at the window end. This concerns medium, geosynchronous and eccentric
  orbits: from latitude 0, longitude 0 with a mask of 10 degrees, the six hours from
  2026-12-23 00:00 UTC lacked the pass of COSMOS 2476 from 1,936 s to 14,312 s. All other
  passes keep their bits. Dips and passes of at most 0.5 s can still be missed, and with a
  positive tolerance those between two samples of the scan, which a smaller
  `:step_seconds` finds.
- With a positive `:time_tolerance_seconds`, the pass functions of `Sidereon.Passes` and
  `Sidereon.Constellation` give the crest as the time and value of the highest elevation
  where it lies in the first or last sampling step of a pass. They gave the start or end
  of the pass, or a lower maximum, mostly for a pass open at the window start with its
  crest soon after. A crest within a second of a window end can still be given about half
  a second off. All other culminations keep their bits.
- The SBAS ionosphere returns for every longitude. A huge one, such as `1.0e155` radians,
  did not return.
- `:backoff` of the fetch functions of `Sidereon.GNSS.Data` holds for products that are
  fetched by their exact identity too; there only `:backoff_s` was read.
- `Sidereon.GNSS.FtpClient` refuses a `:mode` other than `:passive`, which it ignored.
- `Sidereon.GNSS.Ntrip.sourcetable/2` over a raw socket returned the bare reason of a
  connection that failed to open or a request that could not be sent. It returns
  `{:error, {:network, reason}}` like every other network error.
- An impossible calendar date is an error in propagation.
- An epoch labelled `23:59:60` in UTC or GLONASS time is read as the time it states, one
  second after `:59` and one second before `:00`. In SP3 and RINEX clock products, look
  angles, orbit fits, EOP evaluation and ISO 8601 output it was taken for `:59`, so results
  beside a leap second were off by up to a second.
- `Sidereon.GNSS.PreciseEphemeris` samples with cubic clocks at fractional seconds stay at
  the time they state. They were put on the whole second before, which moved a GPS
  satellite by up to 3.2 km. A store written from such samples by an earlier version has
  to be written again; whole-second samples keep their bits.
- The troposphere model `:saastamoinen_niell` and the precise point solves correct
  receivers from 5 km below to 84.8 km above the ellipsoid. Below -100 m and above 10 km
  the delay was zero.
- A `ProductIdentity` with an empty `:format_version` is the one without a version.

## [4.7.0] - 2026-12-22

### Added

- `:nequick_g_arithmetic` chooses the arithmetic of the 3D NeQuick-G model:
  `:exact`, the default, or `:fast`, which is double arithmetic.
  - `Sidereon.GNSS.Ionosphere.nequick_g_stec/3` and `nequick_g_delay/4` take it,
    and so do the solves that can evaluate NeQuick-G:
    `Sidereon.GNSS.Positioning` (`solve/3,4`, `solve_broadcast/3,4`,
    `solve_at_exact_epoch/4,5`, `solve_ssr_at_exact_epoch/5,6`, `solve_batch/2,3`
    with a choice per epoch, `solve_with_doppler/4,5`,
    `solve_with_placement_pseudoranges/4,5`, `solve_with_fallback/4,5`),
    `Sidereon.GNSS.QC` (`fde/3,4`, `robust_fde/3,4`),
    `Sidereon.GNSS.StaticPositioning.solve/2,3` for all its epochs together,
    `Sidereon.GNSS.SBAS` (`solve_broadcast/5,6`,
    `solve_broadcast_at_exact_epoch/6,7`) and
    `Sidereon.GNSS.SPP.solve_spp_from_rinex_obs/2,3`. It has no effect in a solve
    that does not use NeQuick-G. Assembled inputs do not carry it.
  - `:fast` takes about a fifth of the time. Its largest error found in a million
    random rays from the ground to navigation satellites is about `2e-12` relative
    and `3e-11` TECU; rare special rays have larger errors, up to `7e-3` relative
    and 0.5 TECU.
- Optional seven-element 3-hour geomagnetic Ap history (`:ap_array`, accepting
  a 7-element list from `Sidereon.SpaceWeather.ap_array_at/2` or a
  `Sidereon.SpaceWeather.ApHistory` struct from
  `Sidereon.SpaceWeather.ap_history_at_with_policy/3`) on
  `Sidereon.Atmosphere.density/3`, evaluating NRLMSISE-00 `gtd7d` with metric
  flags and `switches[9] = -1`.
- Planetary and lunar body-fixed reference frames in `Sidereon.Astro.BodyFrames`:
  - IAU WGCCRE 2015 rotational models for 61 solar-system bodies (`iau_bodies/0`,
    `iau_body_from_naif_id/1`, `iau_body_info/1`, `iau_orientation_angles/2`,
    `iau_orientation/2`, `iau_orientation_by_naif_id/2`, `IauOrientationAngles`,
    `BodyOrientation`, `BodyFixedFrame`, `BodyFixedPositionKm`, `BodyFixedStateKm`,
    `BodyInertialPositionKm`, `BodyInertialStateKm`). Positions and states carry
    their body and frame in the struct, and mixing frames or center bodies
    returns typed `%BodyFrameError{}`.
  - NAIF binary PCK (`DAF/PCK`) reader and kernel pool supporting segment types
    2, 3, and 20 and inertial base-frame transforms (`parse_daf_pck/1`, `DafPck`,
    `PckSegmentDescriptor`, `PckTransform`, `BinaryPck`, `BinaryPckKernels`,
    `PckError`).
  - Lunar Principal-Axis (PA) and Mean-Earth/Polar-Axis (ME) frames for JPL
    DE421 and DE440 (`moon_frame_series_info/1`, `moon_pa_to_me_matrix/1`,
    `moon_me_to_pa_matrix/1`, `moon_pa_to_me_position/1`,
    `moon_me_to_pa_position/1`, `moon_pa_to_me_state/1`, `moon_me_to_pa_state/1`,
    `moon_pa_to_me_orientation/1`, `moon_me_to_pa_orientation/1`,
    `moon_pa_orientation_from_pck/3`, `moon_me_orientation_from_pck/3`,
    `moon_pa_orientation_from_kernels/3`, `moon_me_orientation_from_kernels/3`,
    and lunar NAIF frame/radius constants).
  - Spherical, oblate, and triaxial ellipsoids (`BodyEllipsoid`), planetocentric
    and planetographic coordinates with East/West longitude sense
    (`PlanetocentricPosition`, `PlanetographicPosition`,
    `planetocentric_to_body_fixed/2`, `body_fixed_to_planetocentric/1`,
    `planetocentric_surface_to_body_fixed/4`, `planetographic_to_body_fixed/3`,
    `body_fixed_to_planetographic/3`, `positive_longitude_sense_for_iau_body/1`,
    `positive_longitude_sense_sign/1`), sub-observer point
    (`sub_observer_point_on_body/3`, `SubPointResult`), surface illumination
    angles (`surface_illumination_angles/4`, `IlluminationAngles`), and
    frame-tagged surface observers (`BodySurfaceObserver`, `LocalEnuBasis`,
    `BodySurfaceLookAngle`, `BodyObserveOptions`, `BodySurfaceObservation`,
    `observe_from_body_surface/3,4`, `BodyObserveError`).
  - Constants: `naif_moon_id/0`, `moon_mean_radius_km/0`, `moon_pa_de421_frame_id/0`,
    `moon_me_de421_frame_id/0`, `moon_pa_de440_frame_id/0` and
    `moon_me_de440_me421_frame_id/0`.
  - Rotations by an orientation, on `Sidereon.Astro.BodyFrames` and on its struct
    `BodyOrientation`: `icrf_to_body_fixed_position/2`, `body_fixed_to_icrf_position/2`,
    `icrf_to_body_fixed_state/2`, `body_fixed_to_icrf_state/2`, `state_transform_6x6/1`,
    `angular_velocity_icrf_rad_s/1` and `angular_velocity_fixed_rad_s/1`.
  - Functions of the structs: `BodyFixedFrame` (`iau/1`, `moon_pa/1`, `moon_me/1`,
    `pck_frame/2`, `center_body_id/1`), `BodyFixedPositionKm.new/2`,
    `BodyInertialPositionKm.new/2`, `BodyFixedStateKm.new/3`,
    `BodyInertialStateKm.new/3`, `IauOrientationAngles` (`pole_ra_0_2pi_rad/1`,
    `prime_meridian_0_2pi_rad/1`, `to_orientation/1`), `BinaryPck` (`load/1`,
    `from_bytes/1`, `file_record/1`, `segments/1`, `orientation/4`, `raw_transform/3`,
    `transform_from_inertial_frame/4`), `BinaryPckKernels` (`new/0`, `load/2`, `len/1`,
    `empty?/1`, `orientation/4`, `push/2`, `push_bytes/2`, `kernels/1`,
    `raw_transform/3`, `transform_from_inertial_frame/4`), `PckTransform`
    (`state_transform_6x6/1`, `angular_velocity_base_rad_s/1`), `BodyEllipsoid`
    (`from_iau_body/1`, `sphere/1`, `oblate/2`, `triaxial/3`, `from_flattening/2`,
    `radii_km/1`, `flattening/1`, `biaxial?/1`, `surface_normal/2`,
    `surface_point_at_direction/2`, `surface_intercept/3`, `nearest_point/2`),
    `PlanetocentricPosition` (`from_degrees/3`, `from_radians/3`, `latitude_deg/1`,
    `longitude_east_deg/1`), `PlanetographicPosition` (`from_degrees/4`,
    `from_radians/4`, `latitude_deg/1`, `longitude_deg/1`), `BodySurfaceObserver`
    (`from_body_fixed/2`, `from_planetocentric/3`, `from_planetographic/3`,
    `position/1`, `surface_normal/1`, `local_enu_basis/1`,
    `look_angle_from_body_fixed/2`), `IlluminationAngles` (`incidence_deg/1`,
    `emission_deg/1`, `phase_deg/1`, `illuminator_elevation_deg/1`) and
    `BodyObserveOptions` (`new/0`, `default/0`, `geometric/0`, `astrometric/0`; fields
    `:light_time`, `:aberration` and `:deflection`).
- BeiDou-3 civilian CNAV (`CNV1`, `CNV2`, `CNV3`) and NavIC L1 (`L1NV`) RINEX 4
  broadcast navigation support in `Sidereon.GNSS.Broadcast`:
  - `NavEpoch`, `ModernNavMessage` (`from_rinex/2`, `rinex_token/1`),
    `BeidouSatelliteType` (`from_code/1`, `reference_axis_m/1`), `BeidouCnavFields` and
    `NavicL1Fields` (`new/0`), and `ModernBroadcastRecord` (`new/8,9`, `from_rinex/1`,
    `to_rinex/1`, `beidou_code_delay_s/2`, `beidou_ionosphere_free_delay_s/3`,
    `navic_l1_code_delay_s/2`, `navic_l5_code_delay_s/1`, `issue/1`,
    `validity_limit_s/1`, `usable?/1`, `delta_a_m/1`, `transmission_time_sow/1`,
    `evaluate/3`).
  - Store and RINEX 4 file helpers: `Broadcast.new/0,1`, `load!/2`,
    `parse_rinex_modern_records/1`, `encode_rinex_modern_nav/1,2`,
    `with_message_preference/2`, `modern_records/1`, `extend_modern_records/2`,
    `select_modern_record_at/3`, `select_modern_by_issue_at/5`,
    `GroupDelays.try_beidou_code_delay_m/2`, and modern BeiDou SPP signal
    variants (`:b1c_data`, `:b1c_pilot`, `:b2a_data`, `:b2a_pilot`, `:b2b_i`).
- Additional JPL/NAIF SPK segment types (1, 5, 8, 9, 12, 13, 14, 15, 17, 18,
  and 19) in both little-endian and big-endian DAF byte orders via
  `Sidereon.Ephemeris`, with typed `{:error, {:non_inertial_frame_rotation, from, to}}`
  errors for unknown or non-inertial segment frames.
- Full-precision pass prediction and media evaluation at `RtklibEpoch`:
  - `Sidereon.ExactPass` (`to_utc_pass/1`), `Sidereon.Passes` (`predict_exact/4,5`,
    `predict_exact!/4,5`, `predict_exact_with_validity/4,5`,
    `pass_instant_to_utc_epoch/1`, `look_angle_at_instant/3,4`,
    `look_angle_at_instant_with_validity/3,4`, `look_angle_arc_at_instants/3,4`,
    `look_angle_arc_at_instants_with_validity/3,4`), the delegates
    `Sidereon.predict_exact_passes/4,5` and
    `Sidereon.predict_exact_passes_with_validity/4,5`, and fleet helpers on
    `Sidereon.Constellation` (`exact_passes/4,5`, `exact_passes_detailed/4,5`,
    `look_angle_arcs_at_instants/3,4`, `look_angle_arcs_at_instants_detailed/3,4`,
    serial and parallel). The `_with_validity` calls and the detailed fleet calls take
    `:validity`, which is `:strict`, the default, or `:permissive`.
  - `Sidereon.GNSS.Troposphere` (`mapping_at_rtklib_epoch/4,5`,
    `mapping_at_rtklib_epoch_detailed/4,5`, `slant_delay_at_rtklib_epoch/6`,
    `slant_delay_at_rtklib_epoch_detailed/6`, `:model` selector on
    `zenith_delay/3,4`, `zenith_delay_detailed/3,4`, `mapping/4,5`, and
    `mapping_detailed/4,5` for `:zwd_altitude_scaled` and `{:vmf1, ah, aw}`,
    plus `zwd_zenith_wet_delay/1,2`, `zwd_zenith_wet_delay_detailed/1,2`,
    `zwd_slant_delay_xyz/3,4`, and `zwd_slant_delay_xyz_detailed/3,4`) and
    `Sidereon.GNSS.Ionosphere` (`ionex_slant_delay_at_rtklib_epoch/7,8`,
    `ionex_slant_evaluation_at_rtklib_epoch/7,8,9`).
    The zenith wet delay profile takes `:min_m`, `:max_m` or both as `:altitude_clamp`,
    `:sea_level_zenith_wet_delay_m` and `:wet_scale_height_m`. `zwd_slant_delay_xyz/3,4`
    also takes them as `:profile`, and `:receiver_lla`.
  - `:elevation_mask_deg` and `:time_tolerance_seconds` options on
    `Sidereon.Passes.predict/4,5`, `Sidereon.Constellation.passes/4,5`, and
    `Sidereon.Constellation.passes_detailed/4,5` alongside the existing
    `:min_elevation` peak-elevation filter.
- TEME-to-GCRS rotation and covariance frame helpers:
  - `Sidereon.Coordinates.teme_to_gcrs_matrix/1` (from `%Sidereon.EOP.TimeScales{}`
    or UTC datetime) and `Sidereon.Conjunction.teme_to_gcrs_position_covariance/2`
    (also delegated as `Sidereon.teme_to_gcrs_position_covariance/2`), plus
    explicit GCRS covariance documentation on `find_tca_conjunctions/7,8` and
    `screen_tca_conjunctions/7,8`.
- Scale-explicit time formats and split-TT `TimeScales` constructors:
  - `Sidereon.GNSS.Time.Iso8601` (`Error`, `Options`, `FormatOptions`,
    `Iso8601DateTime`, `guaranteed_fractional_digits/0`,
    `leap_second_guaranteed_fractional_digits/0`, `max_fixed_fractional_digits/0`,
    `parse_datetime/2,3`, `parse_instant/2,3`, `to_time_scales/1`, `format_fixed/2`,
    `format_full/1`, `format/1,2`, `Error.position/1`). `Options` (`new/0`, `rfc3339/0`)
    has the fields `:allow_24_hour`, `:require_utc_designator`,
    `:allow_space_separator`, `:allow_ordinal_date` and `:allow_lowercase`, and
    `FormatOptions` (`full/0`, `fixed/1`) the fields `:precision`, `:separator`,
    `:date_format` and `:utc_suffix`.
  - `Sidereon.GNSS.Time.GpsCoord` (`Seconds`, `Days`,
    `ModifiedJulianDateSplit`, `gps_epoch_jd/0`, `gps_epoch_mjd/0`,
    `gps_epoch_jdn/0`, `seconds_new/3`, `seconds_from_float/2`,
    `seconds_to_float/1`, `seconds_to_instant/1`, `seconds_from_instant/1`,
    `instant_from_gps_coord_seconds/2`, `instant_to_gps_coord_seconds/1`,
    `days_new/3`, `days_to_float/1`, `days_to_instant/1`,
    `days_from_instant/1`, `mjd_split_new/3`, `mjd_split_to_mjd/1`,
    `mjd_split_to_instant/1`, `mjd_split_from_instant/1`).
  - `Sidereon.GNSS.Time.Ccsds` (`Error`, `CdsPField`, `CdsTime`, `CucPField`,
    `CucTime`, `epoch_mjd/0`, `epoch_jd/0`, `agency_1950_epoch_mjd/0`,
    `cds_p_field_new/3`, `cds_p_field_from_byte/1`, `cds_p_field_to_byte/1`,
    `cds_new/4,5`, `cds_p_field/1`, `cds_p_field_byte/1`, `cds_epoch_mjd/1`,
    `cds_to_instant/1`, `cds_from_instant/1,2`, `decode_cds/1,2`,
    `encode_cds/1,2`, `cuc_p_field_new/3,4`, `cuc_p_field_from_bytes/1`,
    `cuc_p_field_to_bytes/1`, `cuc_new/4,5`, `cuc_p_field/1`,
    `cuc_to_instant/1`, `cuc_from_instant/1,2`, `decode_cuc/1,2`,
    `encode_cuc/1,2`), and `Sidereon.GNSS.Time.TimeModelError`. Options:
    `:epoch`, `:day_width` and `:resolution` for CDS, `:epoch`, `:coarse_octets` and
    `:fine_octets` for CUC, `:include_p_field` for the encoders, and
    `:implicit_p_field`, `:agency_epoch_mjd` (CDS) and `:agency_epoch` (CUC) for the
    decoders, and `:agency_reserved_bits` for `cuc_p_field_new/4`.
  - `Sidereon.EOP.time_scales_from_tt_split/2`,
    `Sidereon.EOP.time_scales_from_tt_split_validated/2,3`, and delegates on
    `Sidereon.GNSS.Time`.
- Multi-source batch observable predictions with optional media delays and
  direct DTED terrain store builders:
  - `Sidereon.GNSS.Observables` (`predict_batch/2,3` and
    `predict_batch_detailed/2,3` extended to `Broadcast`, `PreciseEphemeris`,
    `Interpolant`, and `InterpolantArtifact` with `parallel: true | false`, plus
    `predict_with_media/4,5`, `predict_with_media_detailed/4,5`,
    `predict_batch_with_media/2,3`, `predict_batch_with_media_detailed/2,3`,
    and VMF1 mapping, Galileo NeQuick-G, and `{:ionex_with_policy, handle, policy}`
    media support on `emission_media_batch/3,4` and
    `emission_media_batch_detailed/3,4`).
  - `Sidereon.Terrain.MmapTerrain` (`from_dted_tree/1` and
    `from_dted_tile_list/1`).
- Expanded positioning, differential, PPP, SP3 continuity, orbital decay, and
  time-scale controls:
  - Direct SP3 ionospheric model options (`:beidou_klobuchar`,
    `:galileo_nequick`, `:sbas_iono_grid`) on `Sidereon.GNSS.Positioning`
    (`solve/3,4`, `solve_at_exact_epoch/4,5`, `solve_batch/2,3`,
    `solve_with_doppler/4,5`, `solve_with_placement_pseudoranges/4,5`,
    `solve_with_fallback/4,5`), `Sidereon.GNSS.QC` (`fde/3,4`,
    `robust_fde/3,4`), and `Sidereon.GNSS.StaticPositioning.solve/2,3`
    (refused with `{:error, {:unsupported_option, key}}` on broadcast sources).
  - Solution validation bounds (`:min_plausible_radius_m`,
    `:max_plausible_radius_m`, `:max_converged_residual_rms_m`) and Huber
    convergence tolerance (`:huber_outer_tol_m`) on `Sidereon.GNSS.Positioning`,
    `Sidereon.GNSS.SPP.solve_spp_from_rinex_obs/2,3`,
    `Sidereon.GNSS.QC.robust_fde/3,4`, and
    `Sidereon.GNSS.StaticPositioning.solve/2,3`.
  - Robust Huber weighting (`:huber`, `:huber_k`, `:huber_sigma`,
    `:huber_max_iter`, `:huber_outer_tol_m`), `:pseudorange_code`, and
    `:qzss_clock` options on `Sidereon.GNSS.DGNSS.position/5,6`.
  - Clock-datum `:code_bias` options (`:bias_set`, `:used_observables_per_sat`,
    `:used_observables_default`, `:clock_reference`) and optional per-observation
    `:glonass_channel` on `Sidereon.GNSS.PPPCorrections.build/4` (populating
    `:code_bias_m` and `:diagnostics` on the returned map and on
    `Sidereon.GNSS.PPPCorrections.empty/0`) and across
    `Sidereon.GNSS.PrecisePositioning` (`solve_float/4`, `solve_float_epochs/3`,
    `solve_fixed_epochs/3`, `solve_ppp_auto_init_float/3`,
    `solve_ppp_auto_init_fixed/3`, `Sidereon.GNSS.PrecisePositioning.Kinematic`,
    and `Sidereon.GNSS.PrecisePositioning.RAIM`).
  - Explicit earth-fixed speed bound `:max_speed_m_s` (mutually exclusive with
    `:orbit_class`) on `Sidereon.GNSS.SP3.check_continuity/2`,
    `Sidereon.GNSS.SP3.continuity_verdict/4`, `Sidereon.GNSS.SP3.merge/2`
    (`:verify_continuity`), and `Sidereon.GNSS.Data.verify_merge_report/1`.
  - Full `DecayConfig` and `IntegratorOptions` controls (`:mu_km3_s2`,
    `:integrator`, `:method`, `:min_step`, `:max_step`, `:initial_step`,
    `:max_steps`, `:dense_output`) on `Sidereon.Drag` (`estimate_decay/2,3`,
    `estimate_decay!/2,3`, `estimate_decay_with_context/3,4`,
    `estimate_decay_with_source_and_context/4,5`).
  - `:tcg` and `:tcb` scale names recognized in
    `Sidereon.GNSS.Time.timescale_offset/2` and
    `Sidereon.GNSS.Time.timescale_offset_at/3` (returning the engine's
    `{:error, {:unsupported, "TCG" | "TCB"}}` rather than unknown-scale errors).
- Terrain horizon masks in `Sidereon.TerrainHorizon` (`HorizonMask`, `HorizonStation`,
  `HorizonMaskOptions`, `HorizonSector`, `HorizonLimitingPoint`, `HorizonMaskError`,
  `compute/2,3`, `horizon_mask/2,3`, `sectors/1`, `len/1`, `empty?/1`,
  `observer_ecef_m/1`, `observer_geodetic/1`, `metadata/1`, `azimuth_step_deg/1`,
  `min_range_m/1`, `max_range_m/1`, `range_step_m/1`, `antenna_height_m/1`,
  `sector_at_azimuth_deg/2`, `sector_at_azimuth_rad/2`, `verdict_deg/3`,
  `verdict_rad/3`, `verdict_for_target/2`). `HorizonStation` has the constructors
  `itrf/1`, `geodetic/1`, `terrain_surface_rad/2` and `terrain_surface_deg/2`, and
  `HorizonSector` the accessors `known?/1`, `limiting_point/1`, `elevation_rad/1`,
  `elevation_deg/1`, `range_m/1` and `unknown_reason/1`;
  `HorizonLimitingPoint.elevation_deg/1` gives the angle of a point. The fields of
  `HorizonMaskOptions` (`default/0`) are `:azimuth_step_deg`, `:min_range_m`,
  `:max_range_m`, `:range_step_m`, `:antenna_height_m`, `:earth_model`, `:interpolation`
  and `:coverage`.
- Regional geoid grids, NOAA NGS `.bin` and ISG 2.0 parsers, biquadratic /
  `INTG` interpolation, no-data gap queries, and reference-frame-checked
  vertical datum conversions in `Sidereon.Geoid` (`GeoidReferenceFrame`,
  `VerticalDatum`, `GeoidInterpolation`, `GridRegistration`, `GridRowOrder`,
  `GeoidLengthUnit`, `GeoidReference`, `GeoidGridSpec`, `GeoidLookupError`,
  `proj_gtx_nodata/0`, `ngs_bin_nodata/0`, `ngs_bin_nodata_neg/0`,
  `from_proj_gtx/1`, `from_proj_gtx_with_unit/2`, `from_ngs_bin/1`,
  `from_ngs_bin_with_reference/2`, `from_isg/1`, `from_samples/2,3`,
  `new_cell_centered/7`, `egm96_grid/0`, `grid_metadata/1`,
  `grid_registration/1`, `grid_reference/1`, `grid_with_reference/2`,
  `grid_check_frame_compatibility/2`, `grid_has_nodata?/1`,
  `grid_nodata_count/1`, `grid_is_nodata?/3`, `grid_sample_m/3`,
  `grid_undulation_biquadratic_deg/3`, `grid_undulation_biquadratic_rad/3`,
  `grid_undulation_ngs_intg_deg/3`, `grid_undulation_ngs_intg_rad/3`,
  `grid_undulation_checked_deg/4`, `grid_undulation_checked_rad/4`,
  `grid_undulation_or_gap_deg/4`, `grid_undulation_or_gap_rad/4`,
  `grid_orthometric_height_checked_deg/6`,
  `grid_orthometric_height_checked_rad/6`,
  `grid_ellipsoidal_height_checked_deg/6`,
  `grid_ellipsoidal_height_checked_rad/6`,
  `grid_orthometric_height_or_gap_deg/6`,
  `grid_orthometric_height_or_gap_rad/6`,
  `grid_ellipsoidal_height_or_gap_deg/6`, and
  `grid_ellipsoidal_height_or_gap_rad/6`).
  - `load_proj_gtx/1`, `load_proj_gtx_with_unit/2`, `load_ngs_bin/1`,
    `load_ngs_bin_with_reference/2` and `load_isg/1` are the same as the `from_`
    functions.
  - Accessors of a grid: `grid_n_lat/1`, `grid_n_lon/1`, `grid_dlat_deg/1`,
    `grid_dlon_deg/1`, `grid_lat_min_deg/1`, `grid_lon_min_deg/1`,
    `grid_node_lat_min_deg/1`, `grid_node_lat_max_deg/1`, `grid_node_lon_min_deg/1` and
    `grid_node_lon_max_deg/1`.
  - Functions of the structs: `GeoidReference` (`new/2`, `unspecified/0`,
    `geoid18_conus/0`, `geoid18_prvi/0`, `geoid12b_conus/0`, `geoid12b_alaska/0`,
    `geoid12b_hawaii/0`, `geoid12b_guam/0`, `geoid12b_samoa/0`), `GeoidReferenceFrame`
    (`parse_label/1`, `to_string/1`, `matches?/2`), `VerticalDatum` (`parse_label/1`,
    `to_string/1`), `GeoidInterpolation.to_string/1`,
    `GeoidLengthUnit.to_meters_factor/1` and `GeoidGridSpec.new/6`, whose fields are
    `:lat_min_deg`, `:lon_min_deg`, `:dlat_deg`, `:dlon_deg`, `:n_lat`, `:n_lon`,
    `:registration`, `:row_order`, `:unit` and `:reference`.
- General ellipsoid geodesics, polylines, and geodesic polygons with holes in
  `Sidereon.Geodesic` (`GeodesicEllipsoid`, `GeodesicPolygon`,
  `GeodesicPolygonOptions`, `GeodesicPolygonResult`,
  `GeodesicPolygonWithHolesResult`, `GeodesicError`,
  `polygon_area_perimeter/1`, `polygon_area_perimeter_with/2`,
  `polyline_length/1`, `polygon_with_holes_area_perimeter/2`,
  `polygon_with_holes_area_perimeter_with/3`).
  - `GeodesicEllipsoid`: `new/2`, `wgs84/0`, `grs80/0`, `sphere/1`,
    `equatorial_radius_m/1`, `polar_radius_m/1`, `flattening/1`, `total_area_m2/1`,
    `inverse/5`, `direct/5`, `polyline_length/2`, `polygon_area_perimeter/2`,
    `polygon_area_perimeter_with/3`, `polygon_with_holes_area_perimeter/3`,
    `polygon_with_holes_area_perimeter_with/4`, `polygon/1` and `polyline/1`.
  - `GeodesicPolygon`, which takes its points and edges one at a time: `new/1`,
    `wgs84/0`, `wgs84_polyline/0`, `polyline/1`, `add_point/3`, `add_edge/3`,
    `test_point/3`, `test_point_with/4`, `test_edge/3`, `test_edge_with/4`, `compute/1`,
    `compute_with/2`, `current_point_deg/1`, `is_polyline?/1`, `count/1`, `ellipsoid/1`
    and `clear/1`.
  - `GeodesicPolygonOptions` (`new/2`, `default/0`) has the fields `:reverse` and
    `:signed`, set by `with_reverse/2` and `with_signed/2`.
- ITRF2014 and ITRF2020 tectonic plate motion models and epoch propagation in
  `Sidereon.FrameCatalog` (`TectonicPlate`, `PlateMotionModel`, `OriginRateBias`,
  `PlateRotationPole`, `TerrestrialDisplacementM`, `PlateVelocityEnu`,
  `itrf2014_pmm_poles/0`, `itrf2020_pmm_poles/0`, `itrf2020_pmm_origin_rate_bias/0`,
  `plate_motion_poles/1`, `plate_rotation_pole/2`, `plate_motion_origin_rate_bias/1`,
  `plate_velocity/3`, `plate_velocity_enu/3`, `plate_displacement/5`,
  `propagate_position_on_plate/5`, `transform_between_epochs/7`, `TectonicPlate`
  (`all/0`, `code/1`, `name/1`, `from_name/1`), `PlateMotionModel.poles/1`,
  `PlateMotionModel.pole/2`, `PlateMotionModel.reference_frame/1`,
  `PlateMotionModel.provenance/1`, `PlateMotionModel.origin_rate_bias/1`,
  `PlateVelocityEnu.as_tuple/1`, `TerrestrialDisplacementM.as_tuple/1`).
- NMEA 0183 v4.11 GNS, HDT, THS, ROT, and proprietary sentences (`Gns`, `Hdt`,
  `Ths`, `Rot`, `ProprietarySentence`, `Message`, `ParseOptions`), writers
  (`write_gns/1,2`, `write_hdt/1,2`, `write_ths/1,2`, `write_rot/1,2`,
  `write_vtg/1,2`, `write_gst/1,2`, `write_proprietary/1`), and
  `parse_message/1,2` / `parse_messages/1,2` in `Sidereon.GNSS.NMEA`.
  `ParseOptions` has the fields `:allow_proprietary` and `:require_checksum`, and
  `write_proprietary/1` takes `:include_checksum`. Helpers are `Gns.mode_for_system/2`,
  `Message.into_sentence/1`, `ProprietarySentence.manufacturer_id/1` and
  `ProprietarySentence.sentence_code/1`.
- GPS/QZSS SEM and YUMA almanac parsing, serialization, programmatic
  construction, week-rollover resolution, and `alm2pos` evaluation in
  `Sidereon.GNSS.Almanac` (`AlmanacError`, `AlmanacParseOptions`,
  `AlmanacWriteOptions`, `GpsAlmanacHealth`, `QzssAlmanacHealth`,
  `AlmanacState`, `AlmanacRecord`, `semicircle_to_rad/0`,
  `sem_nominal_inclination_semicircles/0`, `resolve_week_rollover/2,3`,
  `new/2`, `with_title/2`, `record_new/3`, `parse_sem/2,3`,
  `parse_sem_bytes/2,3`, `parse_sem_with_reference_week/2,3`, `parse_yuma/2,3`,
  `parse_yuma_bytes/2,3`, `parse_yuma_with_reference_week/2,3`, `to_sem/2,3`,
  `to_yuma/1,2`, `record/2`, `health_status/1`, `toa_instant/1`,
  `satellite_state_at/2`, `position_ecef_at/2`, `GpsAlmanacHealth.decode/1`,
  `QzssAlmanacHealth.decode/1`, `QzssAlmanacHealth.any_signal_healthy?/1`, and
  `AlmanacRecord` with `new/3`, `with_sem_metadata/4`, `gps_health/1`, `qzss_health/1`
  and `all_signals_healthy?/1`). `AlmanacParseOptions` has the fields `:default_system`,
  `:auto_detect_qzss_prns` and `:rollover_modulus`, and `AlmanacWriteOptions` the field
  `:week_modulo_1024`.
- IGS ERP v2 parsing, zonal-tide restoration (UT1R/UT1S), evaluation, and
  provider conversion in `Sidereon.GNSS.IgsErp` (`ErpError`,
  `ErpCorrelations`, `IgsErpHeader`, `IgsErpRecord`, `ErpEvalOptions`,
  `ErpValue`, `ZonalTideCorrection`, `arcsec_to_rad/0`, `ut1r_term_count/0`,
  `ut1s_term_count/0`, `lunisolar_fundamental_arguments/1`,
  `zonal_tide_ut1r_correction/1`, `zonal_tide_ut1s_correction/1`, `parse/1`,
  `parse_bytes/1`, `has_zonal_tides_removed?/1`, `restore_zonal_tides/1`,
  `evaluate/2`, `evaluate_with_options/2,3`, `evaluate_at_utc_mjd/2,3`,
  `to_iers2010_eop_samples/1,2`, `to_iers2010_provider/1,2`,
  `to_polar_motion_samples/1`). The conversions to daily samples and to a provider
  refuse records more than 37 days apart. The fields of `ErpEvalOptions` (`new/0`,
  `rtklib_compatible/0`) are `:zonal_tide_policy`, which is `:refuse_regularized` or
  `:restore_iers2010`, and `:out_of_range_policy`, which is `:strict` or
  `:extrapolate_rtklib`.
- IERS EOP and leap-second file parsers (`parse_finals2000a/1` for
  `finals2000A.all`/`daily`/`data`, `parse_finals_iau1980/1` for
  `finals.all`/`daily`/`data`, `parse_eop_20_c04/1`, `parse_eop_14_c04/1`,
  `parse_leap_seconds_list/1` for NIST/IETF/IANA/IERS `leap-seconds.list`,
  `parse_iers_leap_second_dat/1` for `Leap_Second.dat`, and
  `parse_tai_utc_dat/1` for USNO `tai-utc.dat`), caller-supplied `TimeTables`,
  `Sidereon.PolarMotionSeriesEarthOrientationProvider`, and table-aware
  coordinate/time/rotation entry points in `Sidereon.EOP`
  (`FinalsTable`, `C04Table`, `LeapSecondFile`, `TimeTables`, `TimeScales`,
  `EopFileError`, `greenwich_mean_sidereal_time_radians/2,3`,
  `gcrs_to_itrs_matrix/2,3`), `Sidereon.Coordinates`
  (`teme_to_gcrs_with_tables/3,4`, `gcrs_to_itrs_with_tables/3,4`,
  `itrs_to_gcrs_with_tables/3,4`, `to_topocentric_with_tables/4,5`),
  `Sidereon.GNSS.Time` (`time_scales_from_utc_with_tables/7,8`,
  `time_scales_from_scale_validated_with_tables/8,9`),
  `Sidereon.Iers2010EarthOrientationProvider.new_with_leap_seconds/2`,
  `Sidereon.Iau2006Rotation` (`from_utc_with_leap_seconds/4`,
  `interpolate_eop_utc/3`, `interpolate_eop_utc_with_leap_seconds/4`),
  `Sidereon.Propagator.PropagationContext.with_body_fixed_frame_provider/2`,
  and `Sidereon.GNSS.Data` Earth orientation archive product helpers
  (`earth_orientation_filename/1`, `earth_orientation_archive_url/1`,
  `earth_orientation_cache_relpath/1`).
  - Rows and conversions of a `finals` table in `Sidereon.EOP`: `finals_rows/1`,
    `finals_row_at/2`, `finals_row_resolved/2,3`, `finals_to_ut1_entries/1,2`,
    `finals_to_iers2010_samples/1,2`, `finals_to_iers2010_provider/1,2`,
    `finals_to_iers2010_provider_with_leap_seconds/2,3`,
    `finals_to_polar_motion_samples/2,3`, `finals_to_polar_motion_provider/2,3` and
    `finals_bracket_iers2010_samples/2,3`. The struct `FinalsTable` has them without the
    prefix (`rows/1`, `row_at/2`, `resolved_row/2,3`, `to_ut1_entries/1,2`,
    `to_iers2010_samples/1,2`, `to_iers2010_provider/1,2`,
    `to_iers2010_provider_with_leap_seconds/2,3`, `to_polar_motion_samples/2,3`,
    `to_polar_motion_provider/2,3`, `bracket_iers2010_samples/2,3`), and
    `first_predicted_mjd/1` and `last_bulletin_b_mjd/1`.
  - The same for a C04 table: `c04_rows/1`, `c04_row_at/2`, `c04_to_ut1_entries/1`,
    `c04_to_iers2010_samples/1,2`, `c04_to_iers2010_provider/1,2`,
    `c04_to_iers2010_provider_with_leap_seconds/2,3`, `c04_to_polar_motion_samples/2`,
    `c04_to_polar_motion_provider/2` and `c04_bracket_iers2010_samples/2,3`, and
    `C04Table` with `rows/1`, `row_at/2`, `to_ut1_entries/1`, `to_iers2010_samples/1,2`,
    `to_iers2010_provider/1,2`, `to_iers2010_provider_with_leap_seconds/2,3`,
    `to_polar_motion_samples/2`, `to_polar_motion_provider/2` and
    `bracket_iers2010_samples/2,3`.
  - Leap-second files: `leap_second_table/1`, `leap_second_to_entries/1`,
    `leap_second_tai_minus_utc_at_mjd/2`, `leap_second_expiration_status_at_mjd/2`,
    `leap_second_is_expired_at_mjd/2` and `leap_second_is_expired_at_jd/2`, and
    `LeapSecondFile` with `leap_second_table/1`, `to_leap_second_entries/1`,
    `tai_minus_utc_at_mjd/2`, `expiration_status_at_mjd/2`, `expired_at_mjd?/2` and
    `expired_at_jd?/2`. `time_tables_new/2` and `TimeTables.new/2` make the
    `TimeTables`.
  - The conversions take `FinalsConversionOptions` (`:prefer_bulletin_b`,
    `:include_predictions`, `:missing_lod`, `:missing_celestial_pole`) or
    `C04ConversionOptions` (`:use_pole_rates`, `:missing_lod`,
    `:missing_celestial_pole`). The other structs are `FinalsRow`, `C04Row`, `Ut1Entry`,
    `LeapSecondEntry`, `LeapSecondFileEntry` and `PolarMotionSample`.
  - `Sidereon.PolarMotionSeriesEarthOrientationProvider` has `new/1`, `with_validity/2`,
    `with_time_tables/3`, `polar_motion_at_tdb_seconds/2`,
    `orientation_at_tdb_seconds/2`, `orientation_handle_at_tdb_seconds/2` and
    `equal?/2`.
  - The product names of `Sidereon.GNSS.Data` are `:finals2000a_all`,
    `:finals2000a_daily`, `:finals_all`, `:eop_20_c04`, `:eop_14_c04`,
    `:iana_leap_seconds_list`, `:iers_leap_seconds_list`, `:iers_leap_second_dat` and
    `:usno_tai_utc_dat`.
- Split Julian date almanac functions for wide historical and future epochs
  in `Sidereon.Astro.Almanac` (`seasons_jd/2,3,4`, `moon_phases_jd/2,3,4`,
  `moon_phase_deg_jd/2,3`, `lunar_solar_eclipses_jd/2,3,4`, and the variants
  `seasons_jd!/2,3,4`, `moon_phases_jd!/2,3,4`, `moon_phase_deg_jd!/2,3` and
  `lunar_solar_eclipses_jd!/2,3,4`), with times on the scale `:tt` or `:tdb`.
  The analytic source takes only TT Julian dates from 2378495.0 to
  2524595.0 (the years 1800 to 2199); farther dates need a kernel.
- Catalog-scale multi-stage TCA conjunction screening in
  `Sidereon.Conjunction` (`default_catalog_grid_memory_bytes/0`,
  `TcaCatalogEntry`, `TcaCatalogScreeningOptions`, `TcaCatalogHit`,
  `TcaCatalogSatelliteError`, `TcaCatalogStageCounts`,
  `TcaCatalogScreeningReport`, `screen_tca_catalog_serial/4,5`,
  `screen_tca_catalog_parallel/4,5`), with the options `:coarse_step_seconds`,
  `:time_tolerance_seconds` and `:max_grid_memory_bytes`.
- Eckstein–Hechler formulation selector (`:orekit | :published`) in
  `Sidereon.Propagator.Analytic` (`eckstein_hechler_mean_elements_with_terms/4`,
  `eckstein_hechler_osculating_elements_with_terms/3`,
  `EcksteinHechlerPropagator.new_with_terms/4`,
  `EcksteinHechlerPropagator.from_mean_elements_with_terms/4`,
  `EcksteinHechlerPropagator.terms/1`).
- Broadcast record selection policy (`:rtklib_nearest_reference | :latest_usable`),
  known transmission/frame time accessors (`DetailedRecord.known_transmission_time_sow`,
  `GlonassRecord.known_message_frame_time_s`), and BeiDou SPP signal / group-delay
  helpers in `Sidereon.GNSS.Broadcast` (`selection_policy/1`,
  `with_selection_policy/2`, `beidou_spp_signals/1`, `with_beidou_spp_signals/3`,
  `beidou_spp_signal_frequency_hz/1`, `beidou_ionosphere_free_code_at/5`, and
  `GroupDelays.beidou_code_delay_m/2`,
  `GroupDelays.beidou_ionosphere_free_delay_m/3`,
  `GroupDelays.beidou_ionosphere_free_code_m/5`).
- Separate placement-pseudorange SPP solves
  (`Sidereon.GNSS.Positioning.solve_with_placement_pseudoranges/4,5`,
  `SppPlacementOptions` with the fields `:pseudoranges_m` and
  `:beidou_if_bias_corrected`) and Doppler Earth-rotation model selection
  (`:earth_rotation` `:rtklib_resdop | :range_derivative` on
  `solve_with_doppler/4,5`).
- Resource-backed SBAS ionospheric grid evaluation with RTCA DO-229D and RTKLIB
  age-scaled variance models in `Sidereon.GNSS.SBAS` (`IonoGrid`,
  `give_variance_m2_for_givei/1`, `udre_variance_m2_for_udrei/1`, plus
  `:sbas_iono_variance_model` and `:sbas_iono_grid` options on `solve_broadcast/5,6` and
  `solve_broadcast_at_exact_epoch/6,7`). `IonoGrid` has `new/2,3`, `variance_model/1`,
  `from_store/2`, `info/1`, `with_variance_model/2`, `slant_delay_m/5`,
  `slant_variance_m2/6`, `slant_variance_do229_m2/5` and
  `slant_variance_m2_with_model/7`. The model is `:rtklib_age_scaled`, the default, or
  `:do229`.
- Bounded-iteration LAMBDA integer least-squares search in `Sidereon.ILS`
  (`max_lambda_search_iterations/0`, `LambdaSearchOptions` with `new/0,1`, `default/0`
  and the field `:iteration_limit`, `lambda_ils_search_with_options/2,3,4`).
- `hydrostatic_troposphere` option (default `true`) on
  `Sidereon.GNSS.RTK.RelposOptions`.
- Dense bounded-variable linear least squares (`lsq_linear_bvls/4,5`, `BvlsOptions`,
  `BvlsResult`), non-negative least squares (`nnls/2,3`, `nnls_with_options/2,3`,
  `NnlsOptions`, `NnlsResult`), Goldfarb–Idnani dense convex quadratic programming
  (`solve_dense_qp/6,7`, `QpOptions`, `QpResult`; constraints without a common point,
  often by rounding as with `x = 0.1`, `y = 0.2` and `x + y = 0.3`, are relaxed by the
  `:tolerance` option, and the result then has the status `:relaxed`), safeguarded
  MINPACK `lmpar` subproblem (`solve_lsq_trust_region_lmpar/6,7`, `:subproblem` option),
  and finite-difference step controls (`compute_absolute_step_2point/2,3`, `:diff_step`
  and `:diff_step_scaling` options on `least_squares/1,2` and
  `least_squares_drop_one/1,2`) in `Sidereon.LeastSquares`. The three linear and
  quadratic solvers return the exact minimizer for the given numbers, each number
  rounded once. A start changes the work and not the result, except where an iteration
  limit or the limit of work ends a solve. Infeasible, unbounded and nonconvex quadratic
  problems are decided exactly. Trust-region solves with `:subproblem`, `:diff_step` or
  `:diff_step_scaling` return finite numbers only. Solves without these options return
  `:infinity` for a final cost beyond the range of a double. `BvlsOptions` has the
  fields `:tol`, `:max_iter` and `:start`, `NnlsOptions` the fields `:max_iter` and
  `:start`, and `QpOptions` the fields `:tolerance` and `:max_steps`, each with
  `new/0,1` and `default/0`. `:diff_step_scaling` is `:unscaled`, the default, or
  `:from_x_scale`.
- Full `OrbitFitOptions` coverage on `Sidereon.OrbitDetermination.OrbitFitOptions`
  and `Sidereon.GNSS.SatelliteEvents.GapFitOptions.fit`: fixed
  `%Sidereon.Drag.SpaceWeather{}` space-weather sources, five-field solar
  radiation pressure and Earth radiation pressure force specs (`srp:`,
  `earth_radiation_pressure:`), map/tuple/`%Sidereon.GeometryQuality.Thresholds{}`
  `:geometry_thresholds` validation, and typed refusal of invalid option keys,
  non-positive thresholds, or mode-mismatched options
  (`%Sidereon.GNSS.SatelliteEvents.SatelliteEventError{kind: :invalid_option}` in
  `Sidereon.GNSS.SatelliteEvents.sp3_orbit_events/1,2`).
- New types besides the `t` of the new structs: `Sidereon.Astro.Almanac` (`split_jd`,
  `time_scale`), `Sidereon.Astro.BodyFrames` (`epoch`, `mat3`, `mat6`,
  `maybe_non_finite`, `moon_frame_series`, `positive_longitude_sense`,
  `sub_point_method`, `vec3`), `Sidereon.Astro.BodyFrames.BodyFixedFrame` (`kind`),
  `Sidereon.Astro.BodyFrames.BodyFrameError` (`kind`),
  `Sidereon.Astro.BodyFrames.BodyObserveError` (`kind`),
  `Sidereon.Astro.BodyFrames.PckError` (`kind`), `Sidereon.Astro.Equinoctial` (`error`,
  `retrograde_factor`), `Sidereon.Atmosphere` (`ap_array`, `option`),
  `Sidereon.Constellation` (`detailed_fleet_exact_pass`,
  `detailed_look_arc_at_instants`, `fleet_exact_pass`), `Sidereon.EOP` (`c04_series`,
  `celestial_pole_convention`, `expiration_status`, `finals_value_source`, `flag`,
  `leap_second_format`, `missing_field_policy`, `validity`), `Sidereon.EOP.EopFileError`
  (`kind`), `Sidereon.ExactPass` (`instant`), `Sidereon.FrameCatalog`
  (`maybe_non_finite`, `maybe_vec3`), `Sidereon.GNSS.Almanac` (`format`,
  `health_status`, `instant`, `maybe_non_finite`), `Sidereon.GNSS.Almanac.AlmanacError`
  (`kind`), `Sidereon.GNSS.Broadcast` (`beidou_satellite_type`, `beidou_spp_signal`,
  `modern_nav_message`, `selection_policy`), `Sidereon.GNSS.Data`
  (`earth_orientation_product`), `Sidereon.GNSS.IgsErp` (`lod_convention`,
  `maybe_non_finite`, `nutation_offset`, `out_of_range_policy`, `ut1_convention`,
  `zonal_tide_policy`), `Sidereon.GNSS.IgsErp.ErpError` (`kind`),
  `Sidereon.GNSS.Ionosphere` (`nequick_g_option`), `Sidereon.GNSS.NMEA`
  (`checksum_state`, `gns_mode`, `ths_mode`), `Sidereon.GNSS.Ntrip` (`connect_reason`),
  `Sidereon.GNSS.Observables` (`ephemeris_source`, `media_corrections`,
  `media_observables`), `Sidereon.GNSS.Positioning` (`doppler_earth_rotation`,
  `nequick_g_arithmetic`), `Sidereon.GNSS.SBAS` (`iono_variance_model`),
  `Sidereon.GNSS.SBAS.IonoGrid` (`igp_input`), `Sidereon.GNSS.Time` (`epoch_error`),
  `Sidereon.GNSS.Time.Ccsds.CdsPField` (`day_width`, `submillis_resolution`),
  `Sidereon.GNSS.Time.Ccsds.CdsTime` (`epoch`, `sub_millis`),
  `Sidereon.GNSS.Time.Ccsds.CucTime` (`epoch`), `Sidereon.GNSS.Time.Ccsds.Error`
  (`kind`), `Sidereon.GNSS.Time.Iso8601.Error` (`kind`),
  `Sidereon.GNSS.Time.Iso8601.FormatOptions` (`date_format`, `precision`, `separator`,
  `utc_suffix`), `Sidereon.Geodesic` (`maybe_non_finite`, `vertex_deg`),
  `Sidereon.Geoid` (`maybe_non_finite`), `Sidereon.Geoid.GeoidLookupError` (`kind`),
  `Sidereon.LeastSquares` (`bound_value`, `diff_step_scaling`, `diff_step`,
  `out_of_range`, `solve_error`, `subproblem`), `Sidereon.LeastSquares.BvlsOptions`
  (`start`), `Sidereon.LeastSquares.BvlsResult` (`status`),
  `Sidereon.LeastSquares.QpResult` (`constraint`), `Sidereon.Passes` (`degrade_reason`,
  `exact_pass`, `instant_input`), `Sidereon.Propagator.Analytic`
  (`eckstein_hechler_terms`), `Sidereon.TerrainHorizon` (`coverage_policy`,
  `earth_model`, `interpolation`, `maybe_non_finite`, `terrain_source`, `verdict`),
  `Sidereon.TerrainHorizon.HorizonMaskError` (`kind`),
  `Sidereon.TerrainHorizon.HorizonSector` (`status`, `unknown_reason`).

### Changed

- Two outputs contain the engine version and change with 4.7.0 for identical
  inputs: the scenario results (`engine_version` and, through it,
  `determinism_fingerprint`), and the default NTRIP `User-Agent`, now
  `sidereon/4.7.0`.
- **Protection levels could be too small.** With several constellations or very
  uneven fault probabilities, `Sidereon.GNSS.ARAIM.araim/3`,
  `araim_with_algorithm/4`, and `araim_detailed/4` (`:conservative` and
  `:maast_automatic`) left out fault modes that the algorithm description of the
  EU-US Working Group C (Version 3.1) keeps. The integrity risk at the returned
  levels was then larger than the allocation, by up to 3% in the cases measured,
  with VPL up to 2 m and HPL up to 0.3 m too small. These modes are now kept. In
  the other cases measured the levels were up to 0.05 m larger than needed, and are
  now tight. EMT changes by up to 0.2 m, and `p_unmonitored` counts the modes that
  the second pass leaves out. Results no longer depend on the order of the
  satellites when fault modes are equally likely; with `:add_first_pass` this
  changes levels by less than 0.0001 m.
- **ARAIM results are exact for the given numbers and rounded once.** With
  `:conservative` and `:maast_automatic`, `vpl_m` is the smallest double at which
  the integrity equation holds, and `hpl_m` is the exact root of the sum of squares
  of both horizontal levels, rounded up. The levels of `:add_first_pass` and all
  other numbers are rounded to the nearest double. Levels for budgets that the
  unmonitored probability or the fault priors almost use up could be too small, and
  are now exact too. In the second pass, a fault mode whose jump is the level of an
  axis counts 1/2 there, and a mode whose tails add up to exactly 1 is removed.
  Ordinary inputs take about as long as in 4.6.0: tens of microseconds for ten
  satellites, a few milliseconds for several hundred fault modes. Inputs that need
  more digits, such as symmetric skies and levels at the jump of a fault mode, take
  up to about 50 ms with a few fault modes, and up to 0.5 s if line-of-sight
  components or nominal biases are below `1.0e-120` but not zero. Several thousand
  fault modes can take up to about 0.13 s, 3 to 11 times as long as in 4.6.0, and
  150,000 take about 1 s.
- `Sidereon.GNSS.ARAIM` (`araim/3`, `araim_with_algorithm/4`,
  `araim_detailed/4`) now refuses both `phmi_vert` and `phmi_hor` set to `0.0`
  with `{:error, :invalid_allocation}`, and accepts `0.0` for `pfa_vert` or
  `pfa_hor` on an active axis when no fault modes are monitored. Range sigmas
  outside `1.0e-30` to `1.0e30` m, sigma ratios above `1.0e15`, nominal biases above
  `1.0e30` m, and nonzero probabilities below `1.0e-100` are refused with
  `{:error, :invalid_ism}` or `{:error, :invalid_allocation}`. A list of fault modes
  that no memory can be reserved for returns `{:error, :numerical_failure}`; a system
  that promises more memory than it has can still end the VM.
  `Sidereon.Reliability.reliability_araim/3` now refuses effective range sigmas
  outside `[1.0e-30, 1.0e30]` m with `{:error, :invalid_ism}`.
- `Sidereon.GNSS.Ionosphere` (`nequick_g_stec/2`, `nequick_g_delay/3`) and GNSS
  solves using 3D NeQuick-G via `galileo_ionosphere: :nequick_g` or
  `:galileo_nequick` (`Sidereon.GNSS.SPP` `solve_spp_from_rinex_obs/2,3`,
  `Sidereon.GNSS.Positioning`, `Sidereon.GNSS.StaticPositioning`,
  `Sidereon.GNSS.QC`, and `Sidereon.GNSS.SBAS` when no SBAS ionospheric grid
  applies) now return the exact values of the published equations, rounded once.
  One ray from the ground takes about 0.6 ms instead of 0.1 ms in the median, and
  one in a hundred more than 1 ms; a solve evaluates a ray that it
  needs again only once, as long as it has at most 114,688 different rays.
  `nequick_g_arithmetic: :fast` keeps the speed. Across 12,000 rays from ground
  receivers to navigation satellites, slant TEC changes by up to `4e-7` TECU,
  and in 99% of them by less than `7e-12` TECU (`2e-12` m). Wrong delays for a
  receiver at a pole are fixed, which shifts polar slant TEC by up to 500 TECU,
  or 80 m on E1, and large longitudes wrap without loss. Unobstructed
  high-altitude two-leg limb rays and very large finite longitudes are now
  accepted, and dipping near-surface chords return `{:error, :invalid_input}`,
  as does a ray from height 0 to a satellite that is below the horizon only by
  rounding, for which 4.6.0 returned 26 to 931 TECU in the cases examined.
- `Sidereon.Atmosphere.density/2,3`, `Sidereon.Drag` (`acceleration/2`,
  `estimate_decay/2,3`, `estimate_decay_with_context/3,4`,
  `estimate_decay_with_source_and_context/4,5`), and numerical drag propagation
  equal the NRL Fortran source of NRLMSISE-00, compiled in double precision, bit
  for bit. At exactly 200 km helium now gets its turbopause and chemistry
  correction, which changes total mass density by up to 2e-6 relative. At other
  altitudes, the derived local solar time, also used for drag at epochs without
  a split TT, changes densities by up to 3e-14 relative, and by up to 1e-7 right
  at local midnight.
- `Sidereon.Atmosphere.density/2,3` now refuses latitudes outside `[-90, 90]`
  degrees with `{:error, {:nif_error, :out_of_domain}}`. Every finite result is
  returned, a negative density included: below 62.5 km, inputs with an `:ap`
  above about 590 that were refused now give a result.
- `Sidereon.Astro.Anomaly` (`mean_to_eccentric/2`, `eccentric_to_mean/2`,
  `eccentric_to_true/2`, `true_to_eccentric/2`, `mean_to_true/2`,
  `true_to_mean/2`, `solve_kepler/2`, and `propagate_kepler/2,3`) now returns the
  double nearest to the exact result over the whole supported range. Realistic
  anomalies change by up to 2e-10 rad for ellipses and 2e-7 relative for open
  orbits when a mean anomaly is solved, and by up to 3e-14 rad (6e-15 relative)
  in the other conversions, and `propagate_kepler/2,3` by up to 2e-13 rad.
  `iterations` of `solve_kepler/2` is still the count to convergence, starting at
  one, and zero for parabolic and exactly circular orbits. Counts can differ:
  `solve_kepler(0.0, 1.5)` now takes 1 instead of 6, and an eccentricity above
  zero up to 1e-10, which gave 0, now has a count. `true_to_eccentric/2`,
  `true_to_mean/2`, `propagate_kepler/2,3` and
  `Sidereon.Astro.Equinoctial.coe2eq/1,2` take every true anomaly of an open orbit
  up to the last double short of the asymptote. 4.6.0 lost digits there (2e-7
  relative in the mean anomaly at 1e-10 rad from the asymptote of an eccentricity
  of 1.5) and refused the last few doubles.
- `Sidereon.OrbitalElements.rv2coe/2,3`, `coe2rv/1,2`, and
  `Sidereon.Astro.Relative.mean_motion_from_state/1` now return the double nearest
  to the exact value of every element and component. Realistic angles change by up
  to 2e-8 rad, the semi-major axis by up to 3e-14 relative, `p` by up to 2e-15,
  positions by up to 4e-15 and velocities by up to 6e-16 relative.
- `Sidereon.OrbitalElements.rv2coe/2,3` has no finite `a` only for an orbital energy
  of exactly zero, for which it returns
  `{:error, {:invalid_argument, :elements_rv2coe}}`. 4.6.0 returned this error for
  every energy within 1e-10 km^2/s^2 of zero.
  `Sidereon.Astro.Relative.mean_motion_from_state/1` now accepts the ellipses among
  these states. Every other state has a finite `a`, nearly rectilinear orbits with
  an eccentricity next to 1 included.
- `Sidereon.Astro.Equinoctial` (`rv2eq/2,3,4`, `eq2rv/1,2`, `rv2mee/2,3,4`,
  `mee2rv/1,2`, `coe2eq/1,2`, `eq2coe/1`, `coe2mee/1,2`, `mee2coe/1`,
  `eq2mee/1`, and `mee2eq/1`) now returns the double nearest to the exact value of
  every element and component, with both retrograde factors. From a state,
  realistic longitudes change by up to 6e-10 rad, the semi-major axis by up to
  3e-14 and `p` by up to 2e-15 relative, eccentricity components by up to 3e-10
  and inclination components by up to 7e-9. `eq2rv/1,2` and `mee2rv/1,2` change by
  up to 2e-10 relative, and conversions between element sets by up to 2e-10 rad
  and 7e-15 relative. `eq2coe/1` derives `arglat` and `truelon` of circular orbits
  from the true longitude. `lambda` of a hyperbolic orbit is now
  `atan2(h, k)` plus the mean anomaly, so it changes by one or two turns when
  `argp + raan` (prograde) or `argp - raan` (retrograde) lies outside `(-pi, pi]`.
  All ten conversions refuse the inclination pole of the retrograde factor only
  within 1e-10 rad of it, where 4.6.0 refused it within 1e-8 rad.
- Two-body conversions and initial orbits accept some inputs that 4.6.0 refused:
  - `rv2coe/2,3`, `rv2eq/2,3,4`, `rv2mee/2,3,4` and `mean_motion_from_state/1`
    accept positions from 1e-9 km instead of 1e-8 km, and every angular momentum of
    a position and a velocity that are not on one line, instead of 1e-8 km^2/s or
    more.
  - `rv2eq/2,3,4`, `mee2eq/1`, `coe2eq/1,2`, `true_to_eccentric/2`,
    `true_to_mean/2` and `propagate_kepler/2,3` accept open orbits next to the
    asymptote.
  - `coe2mee/1,2` no longer reads `a`. `propagate_kepler/2,3` accepts circular and
    equatorial elements of type `:elliptical_inclined`, and circular ones of type
    `:elliptical_equatorial`.
  - `Sidereon.IOD` (`gibbs/3`, `hgibbs/6`, `gauss/15`) treats directions as
    collinear below 1e-15 rad, where 4.6.0 refused a cross product shorter than
    1e-10 km^2. `gauss/15` refuses a determinant of the lines of sight below 1e-11
    of the largest cross product, where 4.6.0 refused one below 1e-10.
- Two-body conversions refuse some inputs that 4.6.0 accepted:
  - `coe2rv/1,2`, `coe2eq/1,2` and `coe2mee/1,2` refuse a circular orbit type with
    an eccentricity of 1e-10 or more.
  - `coe2rv/1,2` and `coe2mee/1,2` refuse a negative eccentricity. `coe2eq/1,2`
    refused it already, and now does for circular orbit types too.
  - `coe2eq/1,2` and `coe2mee/1,2` refuse an inclination that does not fit the orbit
    type and one outside `[0, pi]`. `propagate_kepler/2,3` refuses an inclination
    1e-10 rad or more outside `[0, pi]`. `coe2eq/1,2` refuses an `a` whose sign does
    not fit the eccentricity.
  - `coe2mee/1,2` and `mee2coe/1` refuse open orbits at or beyond the asymptote,
    where `1 + e cos(nu) <= 0`. `coe2rv/1,2` and `mee2rv/1,2` refuse them too, and
    orbits short of it with `1 + e cos(nu)` below 5e-31, which are parabolas within
    1e-15 rad of the asymptote and had no finite result in 4.6.0. `mee2eq/1` refused
    open orbits at or beyond the asymptote already, except within about 1e-11 rad of
    it.
- `Sidereon.IOD` (`gibbs/3`, `hgibbs/6`, `gauss/15`) now returns the double nearest
  to the exact value of every output. The gravitational parameter is exactly
  398600.4415 km^3/s^2, and the 5 degree limits and the determinant limit are
  decided on exact values, so inputs within a few units in the last place of 5
  degrees can switch sides. Over arcs of 20 s to 50 min on orbits from 6,600 to
  50,000 km, the median velocity change is 6e-14 relative for `gibbs/3`, 8e-15 for
  `hgibbs/6` and 3e-11 for `gauss/15`, whose positions change by 3e-13; short arcs
  change more. `gauss/15` now accepts orbits beyond the geostationary altitude,
  epochs in any order, and very short or asymmetric arcs. `gibbs/3` refuses
  collinear pairs on the same side and positions that no conic section joins
  (`:orbit_not_possible`).
- `Sidereon.Lambert.solve/7` now returns the exact solution of the transfer, every
  velocity component rounded once, for all revolution counts, both branches, both
  directions, and 180-degree transfers. It solves the time-of-flight equation of
  Lancaster and Blanchard (1969) in the variables of Izzo (2015) with a
  gravitational parameter of exactly 398600.4415 km^3/s^2. For random transfers
  between 6,600 and 45,000 km, end velocities without a full revolution change by
  up to 4% (2e-5 in the median), and with one to five revolutions by up to 3e-8
  relative. Fast hyperbolic transfers, which 4.6.0 could get entirely wrong,
  change more. Next to the least time for a revolution count, some transfers that
  were refused are now solved, and some that do not exist are now refused. Two
  directions count as the same if the sine of the angle between them is below
  1e-15: parallel positions return `:degenerate_geometry`, and opposite positions
  take the transfer plane from `v1`, which has a range only there.
- The two-body conversions, initial orbit determination, and
  `Sidereon.Lambert.solve/7` refuse inputs far beyond any orbit with their
  existing errors, for example lengths outside `[1e-9, 1e15]` km or angles above
  1e9 rad, and position and velocity on one line. Components below 1e-20 of their
  vector count as zero. The documentation of each call gives its range.
- `Sidereon.SGP4.fit_tle/1,2` starts from the new equinoctial conversion, and the
  precise-orbit fits of `Sidereon.OrbitDetermination` without an initial state
  from the new Herrick-Gibbs estimate, so their results can change in the last
  digits.
- Site-wise VMF1 mapping (`Sidereon.GNSS.Troposphere` `mapping/4,5`,
  `mapping_detailed/4,5`, `mapping_at_rtklib_epoch/4,5`,
  `mapping_at_rtklib_epoch_detailed/4,5`, `Sidereon.GNSS.Observables`
  `{:vmf1, ah, aw}`, and `Sidereon.GNSS.PrecisePositioning` `{:vmf1, samples}`)
  now returns the exact value of the published equations (Böhm, Werl, and Schuh
  2006; IERS Conventions 2010), rounded once, with their printed constants as exact
  decimals. For realistic inputs, hydrostatic mapping factors change by up to 6e-10
  relative (9e-9 absolute) and wet mapping factors by up to 2e-9 relative (3e-8
  absolute). Coefficients near the end of the double range give a finite value
  instead of `0.0`. One evaluation takes about 0.4 µs instead of 0.05 µs.
- `Sidereon.Statistics.shapiro_wilk/1` now returns the exact values of the
  published equations, rounded once: Shapiro and Wilk (1965) for three values,
  Royston (1992) from four. For realistic samples of 3 to 6000 values, `w` changes
  by up to 7e-9 and `p_value` by up to 3e-6 relative. Reversing the sample,
  changing its sign or scaling it by a power of two does not change a bit, and
  three values of which two are equal give exactly `w: 0.75, p_value: 0.0`. A call
  takes 3.3 times as long for 3 to 5 values, 1.7 times for 100, and 1.1 times from
  500.
- `Sidereon.GNSS.RTCM.evaluate_ssr_vtec/5` now returns the exact value of the
  equations of IGS SSR 1.00, section 4.5.1, rounded once, for every output, and
  decides the horizon and the layers on exact values. In 570,000 random cases with
  receivers on the ground, satellites above 5 degrees, pierce points up to 85
  degrees of latitude and one layer of degree 4 to 16, 99.9% of the angles change
  by less than 2e-13 rad. With coefficients other than the constant term up to 5
  TECU, 99.9% of the values change by less than 4e-10 TECU (VTEC), 7e-10 TECU
  (STEC) and 2e-10 m (delay); with coefficients up to the end of their range, by
  less than 1e-8 TECU, 3e-8 TECU and 5e-9 m. Single cases change by up to 1e-10
  rad, 4e-7 TECU and 1e-7 m, and by more next to the poles, the horizon or a layer.
  The sun-fixed longitude can be `2*pi` when it is just below a full turn. A
  frequency whose square overflows gives a delay and advance of zero instead of a
  refusal.
- `Sidereon.Astro.Relative` (`cw_stm/2`, `cw_stm!/2`, `cw_propagate/3`,
  `cw_propagate!/3`) now returns the doubles nearest to the exact values of the
  closed-form Hill / Clohessy–Wiltshire solution. Across realistic LEO through
  GEO orbits over 1 s to 1 yr, `cw_stm/2` changes by up to 7e-13 relative in
  norm (5e-8 on non-root entries) and `cw_propagate/3` by up to 2e-11 relative
  in position norm and 4e-12 in velocity norm, returns the exact input state at
  `dt = 0`, and refuses extreme-scale states whose true propagated coordinates
  overflow binary64.
- `Sidereon.GNSS.Positioning.solve_batch/2,3` checks the batch-wide options
  before the epochs. A bad `:nequick_g_arithmetic`, `:galileo_nequick`,
  `:beidou_klobuchar`, `:sbas_iono_grid`, `:troposphere_model`, `:qzss_clock`,
  `:pseudorange_code` or `:glonass_channels` is refused with an empty list too.
  With `robust: true`, these and a bad `:max_pdop`, `:max_gdop`,
  `:min_plausible_radius_m`, `:max_plausible_radius_m` or
  `:max_converged_residual_rms_m` now return `{:error, reason}` for the whole
  call, where 4.6.0 returned `{:ok, [error: reason]}` with one error per epoch,
  or `{:ok, []}` for an empty list. A bad batch-wide value is refused even if
  every epoch overrides it; 4.6.0 used the value of the epoch, except for
  `:max_pdop` and `:max_gdop` without `robust: true`.
- Pass searches (`Sidereon.Passes` `predict/4,5`, `predict_exact/4,5` and
  `predict_exact_with_validity/4,5`, and `Sidereon.Constellation` `passes/4,5`,
  `passes_detailed/4,5`, `exact_passes/4,5` and `exact_passes_detailed/4,5`) refuse
  a request of more than 1e8 sampling steps, a century at one step a minute. The
  window, the step, the elevation mask, the mean motion or the eccentricity can cause
  it, and the error of the exact searches names the field, such as
  `"coarse_step_seconds"`. 4.6.0 overflowed, ran for a very long time or ran without
  end for such requests.
  `Sidereon.Constellation.passes/4,5` leaves such a satellite out, and
  `exact_passes/4,5` returns the error.
- Broadcast, SBAS and SSR sources measure a time that lies more than a week from the
  reference epoch of the selected record by the full time difference. 4.6.0 reduced
  times in seconds to the week. Times within a week keep their bits.
- Calls whose native part can take more than 1 ms now run on dirty CPU
  schedulers: position error metrics from a covariance, SP3 coverage, prediction
  and merge reports, product staleness selection, the checksum of a precise
  interpolant store, broadcast record and RINEX clock record lists, bias
  notices, TLE file and CDM parsing, NTRIP sourcetables in a stream, antenna
  phase-center lookups, C/A code correlation and replicas, coverage masks, TEC
  leveling, cycle-slip detection, smoother histories, RTK arcs, satellite event
  reports, archive listing lookups, terrain tile and horizon lists, IERS 2010
  orientation, copies and comparisons of Earth-orientation providers and of
  kernel and geoid grids, batch link-budget, leap-second and residual
  statistics, space-weather diagnostics, the default options of
  `Sidereon.GNSS.PredictionQuality`, and `Sidereon.GNSS.QC` chi-square quantiles
  at full accuracy. Other processes keep running during such a call. The call itself
  can wait while all dirty CPU schedulers are busy.
- Loading, aligning and merging an SP3 product builds an index for its queries,
  which takes 4 to 8% more memory per product.
- The engine dependencies are `sidereon` 4.7.0, `sidereon-core` 4.7.0 and
  `trust-region-least-squares` 0.14.0, with these changes:
  - `Sidereon.GNSS.Broadcast.parse/2` and `load/2` retain RINEX 4 BeiDou
    B-CNAV1/2/3 (`CNV1`, `CNV2`, `CNV3`) and NavIC L1 (`L1NV`) ephemeris records
    alongside legacy records while preserving default `:legacy` selection and
    `{:b1i, :b3i}` behavior on mixed files; `with_beidou_spp_signals/3` refuses
    equal-frequency signal pairs (such as `{:b2i, :b2b_i}` or
    `{:b1c_data, :b1c_pilot}`) with `{:error, {:invalid_input, reason}}`.
  - Code- and message-specific BeiDou CNAV and NavIC L1 broadcast group delays
    are applied consistently across SPP (`Sidereon.GNSS.Positioning.solve/3,4`,
    `solve_with_doppler/4,5`, `solve_with_placement_pseudoranges/4,5`,
    `solve_rtklib/4`), static positioning, DGNSS, FDE (`Sidereon.GNSS.QC.fde/3,4`),
    observable prediction, SBAS, SSR, tight GNSS/INS fusion, and scenario
    simulation. Missing group delays return typed errors
    (`:missing_broadcast_group_delay` in `Positioning`, `DGNSS`, and `QC`;
    `%RtklibSppError{kind: :missing_group_delay}` in `solve_rtklib/4`;
    `{:missing_broadcast_group_delay, msg}` in `GroupDelays` and
    `ModernBroadcastRecord`; `MISSING_BROADCAST_GROUP_DELAY` in detailed
    observable errors), and non-finite or overflowing BeiDou group delays are
    refused with `:non_finite_input` or `:non_finite_result`.
  - `Sidereon.Ephemeris` evaluates Type 21 Modified Difference Arrays of a high
    order, for which a factorial overflowed before.
  - `Sidereon.GNSS.DGNSS` (`corrections/4,5`, `apply/2`, and `position/5,6`)
    rejects duplicate base observations or correction keys whose tokens parse
    to the same satellite (including distinct spellings such as `"G05"` and
    `"G5"`) with `{:error, :invalid_input}` regardless of input order;
    `position/5,6` also rejects solutions whose doubled differential covariance
    or baseline vector overflows binary64 and computes subnormal/extreme
    baseline norms via nested `hypot`.
  - `Sidereon.GNSS.QC.fde/3,4` places broadcast satellites and selects
    broadcast records at `t_rx_j2000_s` rather than shifting placement to
    `t_rx_second_of_day_s`, and broadcast solves (`Sidereon.GNSS.Positioning.solve/3,4`,
    `solve_with_placement_pseudoranges/4,5`, `Sidereon.GNSS.QC.fde/3,4`) retain
    finer sub-second `t_rx_second_of_day_s` fractions when consistent.
  - `Sidereon.GNSS.Ionosphere` (`ionex_slant_delay/7,8`,
    `ionex_slant_evaluation/7,8,9`, `ionex_slant_batch/2,3`) converts
    fractional-second split-JD instants via exact split seconds instead of
    collapsing through a single binary64 J2000 second.
  - `Sidereon.GNSS.Time`, `Sidereon.EOP`, and `Sidereon.Coordinates`
    (`time_scales_from_utc_with_tables/7,8`,
    `time_scales_from_scale_validated_with_tables/8,9`,
    `Sidereon.Iers2010EarthOrientationProvider`, and `Sidereon.Coordinates`
    frame transforms): accept valid calendar labels at the start of year `0000`
    in TAI/TT/TDB; evaluate pre-1972 rubber-era TAI-to-UTC lookups on split
    Julian dates (eliminating +50 ms and +100 ms TT jumps before `1961-08-01`
    and `1968-02-01`); resolve split JDs within 0.5 ULP of `60.0` s before a
    positive leap second in UTC/GLONASST to `23:59:60.0` UTC instead of next
    midnight; avoid panics in `TimeTables` UT1 coverage queries on empty
    leap-second or out-of-order UT1 slices; and prevent unbounded loops on large
    opposite-sign split Julian dates across `RtklibEpoch`, SP3, troposphere,
    ionosphere, and pass-instant conversions.
  - `Sidereon.GNSS.CarrierPhase.smooth_code/1,2` evaluates band-1 phase
    differences in exact rational arithmetic when raw phase metres overflow
    binary64, recovering finite Hatch-smoothed code while returning an error
    only when the smoothed code itself overflows.
  - `Sidereon.SourceLocalization` (`locate_source/3,4`,
    `closed_form_initial_guess/3,4`) and positioning residual RMS
    (`Sidereon.GNSS.Positioning.solve/3,4`, `solve_with_doppler/4,5`,
    `solve_with_placement_pseudoranges/4,5`, `Sidereon.GNSS.DGNSS.position/5,6`,
    `Sidereon.GNSS.SBAS.solve_broadcast/5,6`) scale residual sums by a power of
    two to avoid intermediate overflow and subnormal underflow to `0.0`.
  - `Sidereon.GNSS.SPP.spp_inputs_from_rinex_obs/2,3` rolls converted
    receive-time seconds rounding up to `60.0` onto the start of the next
    minute instead of rejecting valid epochs near a minute boundary, and
    `Sidereon.GNSS.SPP.spp_inputs_from_rtcm_msm/3,4` falls back to the next
    preferred signal code when a higher-priority cell carries an invalid or
    missing pseudorange.
  - `Sidereon.GNSS.Attitude`, `Sidereon.EclipseSeason`, `Sidereon.Angles`, and
    `Sidereon.Astro.Almanac` recover finite Sun-normal, turn-timing, yaw, and
    angular-geometry values when intermediate vector norms overflow or
    underflow.
  - `Sidereon.GNSS.RTK.RtklibRelpos.rtklib_maxsat/0` increased from 204 to 221
    to include BeiDou PRNs 47–63.
  - RTK receiver-antenna failures (`ReceiverAntennaError`) across
    `Sidereon.GNSS.RTK.solve_rtk_float/1`, `Sidereon.GNSS.RTK.solve_rtk_fixed/1`,
    `Sidereon.GNSS.RTK.solve_arc/2`, `Sidereon.GNSS.RTK.solve_static_arc/2`,
    `Sidereon.GNSS.RTK.update_epoch/3`,
    `Sidereon.GNSS.RTK.solve_wide_lane_fixed_arc/4`,
    `Sidereon.GNSS.RTK.solve_wide_lane_fixed_static_arc/4`,
    `Sidereon.GNSS.RTK.solve_static_rinex_rtk_baseline/5`,
    `Sidereon.GNSS.RTK.solve_static_reference_station_rinex/5`,
    `Sidereon.GNSS.RTK.solve_wide_lane_fixed_rinex_rtk_baseline/5`, and
    `Sidereon.GNSS.RTK.MovingBaseline.solve_epochs/2` now report the specific
    engine error kind `{:error, {:receiver_antenna, :missing_pcv | :invalid_geometry}}`
    instead of collapsing both variants to the bare atom `{:error, :receiver_antenna}`.
  - Apparent-disc penumbra and annular occultation in `Sidereon.Eclipse`,
    `Sidereon.Forces.SolarRadiationPressure`,
    `Sidereon.Forces.Ecom2SolarRadiationPressure`, and orbit fits through
    penumbra use the cancellation-free two-disc lens area and forward-mode
    gradient formulation, eliminating fractions outside `[0, 1]` and tangency
    derivative spikes while keeping full-sunlight and full-umbra bits unchanged.
  - TLE assumed-decimal scaling of `B*` and the second mean-motion derivative
    uses `libm::pow(10.0, exp)` instead of integer `powi` (1 ULP difference at
    exponent `-5` affecting `Sidereon.parse_tle/2`, `Sidereon.Format.TLE`,
    `Sidereon.Format.OMM`, and dependent `Sidereon.SGP4` propagations).
  - SGP4 element-set bridges and propagator constructors refuse non-SGP4
    `ephemeris_type` values outside `nil`/blank, `0`, or `2` (including type-4
    SGP4-XP records) across `Sidereon.parse_tle/2`, `Sidereon.Format.TLE`,
    `Sidereon.Format.OMM`, `Sidereon.SGP4`, `Sidereon.Passes`,
    `Sidereon.Constellation`, `Sidereon.Coverage`, and `Sidereon.Conjunction`,
    while TLE and OMM parsing and serialization continue to preserve any
    ephemeris type.
  - Post-decay quadratic-rebound detection on SGP4 decay-latched propagation
    (`Sidereon.SGP4.propagate_with_decay_latch/2,3`), `Sidereon.Passes`,
    `Sidereon.Constellation`, `Sidereon.Coverage`, and `Sidereon.Conjunction`
    rejects states whose secular semi-major axis has already passed through
    decay (`tempa <= 0` or `a_m < 1` Earth radius), while plain
    `Sidereon.SGP4.propagate/2` retains existing SGP4 output bits.
  - BeiDou ionosphere-free broadcast SPP (`Sidereon.GNSS.Positioning`,
    `Sidereon.GNSS.StaticPositioning`, `Sidereon.GNSS.Scenario`) accounts for
    the B3I broadcast clock datum; SBAS and SSR BeiDou differential code
    corrections use the configured BeiDou carrier and IOD-matched group delay
    (`Sidereon.GNSS.SBAS`, `Sidereon.GNSS.SSR`); precise SP3 clocks with
    broadcast context retain their product clock datum for ionosphere-free code;
    and exact-epoch BeiDou broadcast record selection applies the 14 s GPST/BDT
    offset when comparing `toe` distances (`Sidereon.GNSS.Broadcast`).
  - LAMBDA's default search budget increased from 10,000 to 1,000,000
    iterations in `Sidereon.ILS.lambda_ils_search/3` and
    `Sidereon.GNSS.RTK.RtklibRelpos`, allowing larger ambiguity sets to resolve
    where earlier releases remained float.
  - Gravitational light deflection inside a deflecting body's apparent disk
    (Sun, Jupiter, Saturn) follows ERFA 2.0.1 `eraLdsun`/`eraLd` tapering
    inside the ERFA limiter cone instead of diverging near the center
    (`Sidereon.Astro.Observe`, `Sidereon.Astro.Almanac`), while keeping every
    bit outside the limiter unchanged.
  - Pre-1972 UTC `TimeScales` keeps rubber-second offsets and subseconds
    separate from the Julian-day second count and evaluates pre-1972 `:60`
    labels at day fraction `1.0`, and `TimeTables` extends UT1 coverage into
    1960–1971 when paired with a standard post-1972 leap-second table starting
    at MJD 41317 (`Sidereon.GNSS.Time`, `Sidereon.Coordinates`, `Sidereon.EOP`).
  - RINEX 3/4 `.9999E+09` unknown transmission-time and GLONASS/SBAS
    message-frame-time sentinels are treated as unknown during
    `Sidereon.GNSS.Broadcast` sorting and deduplication (yielding to known-time
    copies on equal-`toe` ties while retaining stated values for writing).
  - `Sidereon.GNSS.RTK.RtklibRelpos` masks caller-supplied
    `RelposObservation.lli` to the standard two loss-of-lock bits (`0x03`) so
    upper bits cannot trigger spurious ambiguity resets.
  - `Sidereon.GNSS.QC.raim_fde_design/1,2` computes its global chi-square
    threshold with `chi2_isf` instead of `chi2_inv(1.0 - p_fa, dof)` (avoiding
    `1.0 - p_fa` cancellation and shifting default thresholds by up to 1 ULP),
    and `Sidereon.GNSS.QC.fde/3,4` admits `:degenerate_geometry_gdop` to
    leave-one-out exclusion alongside `:degenerate_geometry_pdop`.
  - Multi-satellite orbit determination
    (`Sidereon.OrbitDetermination.fit_sp3_precise_orbits/2,3`,
    `fit_sp3_ecef_precise_orbits/2,3`,
    `fit_precise_ephemeris_sample_orbits/2,3`,
    `fit_precise_ephemeris_state_sample_orbits/2,3`, and their `_with_validity`
    variants) deduplicates and orders requested satellite IDs before fitting.
  - `Sidereon.GNSS.Data.allowed_hosts/0` includes `datacenter.iers.org`,
    `hpiers.obspm.fr`, `maia.usno.navy.mil`, and `data.iana.org`.
  - Existing `Sidereon.Geoid` constructors (`load_egm96_dac/1`,
    `load_proj_egm96_gtx/1`, `load_egm2008_raster/2`,
    `load_egm2008_raster_window/2,6`, and `egm96_grid/0`) now attach their
    `GeoidReference` metadata (`GeoidReference.egm96/0`,
    `GeoidReference.egm2008/0`).

### Fixed

- `Sidereon.Astro.Equinoctial.eq2rv/1,2` and `mee2rv/1,2` return
  `{:error, :invalid_input}` for refused elements. Before, they returned
  `{:ok, %{position_km: :error, velocity_km_s: :invalid_input}}`, and the
  variants with `!` returned that map.
- **ARAIM could use a set of satellites that gives no position.** When the
  satellites that remain without one fault mode all lie on one cone, for example at
  one elevation, they do not determine a position. Rounding decided whether
  `Sidereon.GNSS.ARAIM.araim/3`, `araim_with_algorithm/4` and `araim_detailed/4`
  noticed this. With seven satellites, six of them at the same elevation, they
  returned an HPL of 18.4 m and a VPL of 27.5 m as available, although no level
  exists. The result is now unavailable with levels of `:infinity`. A fault mode is
  monitorable when the line-of-sight components of the remaining satellites, taken
  per receiver clock, differ from their mean by more than `2^-46` (root sum of
  squares) along every direction. Levels for satellites close to one cone were too
  small as well.
- `Sidereon.GNSS.ARAIM.Row.from_az_el_deg/4,5` and `Geometry.from_az_el_deg/3`
  return an error for a receiver or an angle outside its range. Before, they raised
  `CaseClauseError`.
- `Sidereon.Sidereal.filter/2,3` refuses a period of more than `2^32` sample
  intervals with `{:error, :invalid_input}`. 4.6.0 took memory for every phase bin,
  and very long periods ended the VM. A period for whose phase bins the system refuses
  the memory returns the same error. Where the system grants more memory than it can
  provide, a long period below that limit can still end the VM. The mean of samples
  whose sum is beyond the range of a double is the exact mean rounded once, and
  `:robust_mad` and `{:ewma, alpha}` also work where a difference of two samples is
  beyond it. A series with a filtered sample beyond the range returns
  `{:error, :invalid_input}`. 4.6.0 returned `{:error, :invalid_input}`,
  `{:error, {:invalid_argument, :sidereal_filter_series}}` or, with `:robust_mad`,
  wrong values in such cases.
- `Sidereon.Sidereal.periodicity_strength/2,3` takes memory only for the phase bins
  that hold samples. In 4.6.0 a period of very many sample intervals ended the VM.
  Where a sum, median, spread or residual of samples near the largest double is beyond
  the range of a double, the whole score is computed with 53 bits and an unbounded
  exponent range. 4.6.0 could return a wrong score or
  `{:error, {:invalid_argument, :sidereal_periodicity_strength}}` there. All other
  scores are unchanged.
- `Sidereon.Estimation.mad/1,2` and `mad_spread/1,2` give the spread of samples of
  about `1.0e307` and more also where a sum or a deviation is beyond the range of a
  double, and return an error for a spread that is itself beyond it. `ewma/3`,
  `ewma_update/3`, `ewma_power_of_two/3` and `ewma_update_power_of_two/3` give the
  exact update rounded once where the difference of their arguments is beyond the
  range. 4.6.0 could raise `ArgumentError` in these cases.
- `Sidereon.LeastSquares.least_squares/1,2` and `least_squares_drop_one/1,2` return
  `{:error, {:out_of_range, number}}` for a solve that ended because a number is
  beyond the range of a double. `number` is `:initial_cost`, `:step_cost`,
  `:gradient`, `:parameter_norm` or `:step`. 4.6.0 returned
  `{:error, :svd_backend_error}`, which remains for other failures, such as a Jacobian
  beyond that range.
- The built-in loss functions, Jacobian scaling and dot products of
  `Sidereon.LeastSquares` solves give the same bits on every platform. Results can
  change in the last bits.
- `Sidereon.SourceLocalization.locate_source/3,4` refuses a solution whose cost,
  optimality, condition number or GDOP is beyond the range of a double with
  `{:error, {:invalid_input, field, "must be finite"}}`. 4.6.0 returned
  other errors for these, such as `{:error, :initializer_singular}`.
- `Sidereon.GNSS.Ntrip` with `tls: true` connects. Before, no stream and no
  sourcetable of NTRIP 1.0 got a connection, because the client named no certificate
  authorities. It uses those of the operating system and checks the host name. The new
  option `:cacertfile` names a file of other authorities.
- `Sidereon.GNSS.Ntrip.Stream` reconnects after a socket error, and ignores messages of
  a connection that it has closed. Both ended the process, the second one for instance
  when more data followed a corrupt chunk.
- After a reconnect, `Sidereon.GNSS.Ntrip.Stream` decodes messages from the start of the
  new data, and measures `:stall_timeout_s` from the new connection. Before, the rest of
  a message of the old connection could hide the first messages of the new one, and a
  slow answer could count as a stall. A connection whose request cannot be sent is
  closed.
- `Sidereon.GNSS.Ntrip.stream/1` ends its process and its connection with the
  enumeration, removes their messages, and gives only payload of its own connection.
- The end of an NTRIP connection in a long sourcetable no longer holds up a scheduler.
- These calls return an error when a number of the result is infinite or undefined
  as a double. Before, in 4.6.0 too, they raised `ArgumentError`:
  - `Sidereon.Astro.Equinoctial.mee2coe/1` for a parabolic orbit, whose semi-major
    axis is infinite, with `{:invalid_argument, :equinoctial_mee2coe}`. The other
    conversions of the module that raised for arguments of a wrong type return such
    an error too.
  - `Sidereon.Estimation.normalized_innovation/2`, `nis/2`, `nis_statistic/2`,
    `nis_gate/4`, `nis_gate_test/4`, `alpha_beta_predict/2`,
    `alpha_beta_apply_measurement/4`, `alpha_beta_filter_step/4` and
    `cfar_ca_threshold/3`, with `{:invalid_input, "result", "not finite"}`.
  - `Sidereon.GNSS.Signal.Analysis.code_rate_hz/1`, with
    `{:invalid_input, "code_rate_hz", "not finite"}`.
  - `Sidereon.GNSS.PrecisePositioning.CycleSlip.melbourne_wubbena_cycles/1`,
    `geometry_free_m/1`, `update_melbourne_wubbena/2,3` and
    `update_geometry_free/3,4,5`, of kind `:non_finite_observation`.
  - `Sidereon.GNSS.PrecisePositioning.TEC.level_slant_tec_arc/1,2`, of kind
    `:non_finite_tec`.
  - `Sidereon.GNSS.PrecisePositioning.Kinematic.predict_kinematic_state/4,5`, of kind
    `:invalid_input`.
  - The filter updates of `Sidereon.GNSS.Fusion` (`update_loose/2`, `update_tight/3`,
    `update_stationary/1`, `update_non_holonomic/1` and their recorded and
    time-synchronized forms), with `{:invalid_input, "result", "not finite"}`.
  - `Sidereon.GNSS.PrecisePositioning.RAIM.protection_levels/2,3` and
    `protection_levels_with_weights/3,4`, of kind `:numerical_protection_level`.
  - `Sidereon.GNSS.ARAIM.SatelliteIsmModel.add_v3_0/6`, with `:numerical_failure`.
  - `Sidereon.Forces.SolarRadiationPressure.with_pressure_and_spacecraft/5`, of kind
    `:invalid_input`.
- The `ArgumentError` for a result with an infinite or undefined number now says so
  in `Sidereon.GNSS.QC` `raim/1,2` and `raim_for_solution/1,2`,
  `Sidereon.Forces.TwoBody.acceleration/2`, `Sidereon.Forces.J2.acceleration/2`,
  `Sidereon.Iau2006Rotation` `to_itrs/2` and `to_gcrs/2`, and `Sidereon.RF`
  `fspl_batch/2` and `link_margin_batch/1`. Before, its message was only "argument
  error".
- `Sidereon.solid_earth_tide/7,8` returns an error when a Sun or Moon position close
  to the geocenter gives a displacement that is not finite.
- Heights from a DTED directory return an error when a tile file or directory cannot
  be examined, for example without search permission, instead of the sea-level height
  of a missing tile.
- NMEA parsing in `Sidereon.GNSS.NMEA`,
  `Sidereon.GNSS.RINEX.Observations.encode_crinex/1` and
  `Sidereon.GNSS.Data.newest_published_product/3` no longer fail in the native code
  on text with characters of more than one byte.
- Geoid undulations and height conversions reduce a longitude of 2^55 rad (about
  3.6e16) or more in magnitude as the exact value of the number given. 4.6.0 read an
  unrelated meridian there, and a regional grid failed above about 3e306 rad.
- `Sidereon.GNSS.SatelliteEvents.sp3_orbit_events/1,2` returns a
  `SatelliteEventError` of kind `:gap_fit_options`, with the refusal of the orbit
  fit in `detail.source`, when no samples can be fitted with the options in
  `gap_fit.fit`, with or without a gap in the series. Before, every gap was
  listed as untested with reason `:fit_failed` and a maneuver in it stayed
  unseen. A fit that fails on the samples of one gap is still listed for that
  gap.
- Converted non-UTC `%DateTime{}` values to UTC using their own `utc_offset`
  and `std_offset` (without requiring a time zone database) across every public
  call that accepts a `DateTime`, instead of reading local wall-clock calendar
  fields as UTC. Affected released calls:
  - Since 0.9.0: `Sidereon` (`propagate/2`, `predict_passes/4,5`,
    `teme_to_gcrs/2,3`, `geodetic/2`, `ground_track/2,3`, `eclipse/3`,
    `look_angle/3,4`, `doppler/4`), `Sidereon.SGP4` (`propagate/2`, plus
    `%Sidereon.Elements{epoch: ...}` in `propagate_batch/3` and
    `propagate_with_decay_latch/3`), `Sidereon.Passes` (`predict/4,5`,
    `predict!/4,5`), `Sidereon.Constellation` (`propagate_all/2`,
    `visible_from/3,4`, `look_angle_arcs/3,4`, `look_angle_arcs_detailed/3,4`,
    `ground_tracks/2,3`, `ground_tracks_detailed/2,3`, `passes/4,5`,
    `passes_detailed/4,5`), `Sidereon.Coordinates` (`teme_to_gcrs/2,3`,
    `gcrs_to_itrs/2,3`, `itrs_to_gcrs/2`, `to_topocentric/3,4`,
    `gcrs_to_mean_of_date_matrix/1`, `mean_of_date_to_gcrs_matrix/1`,
    `gcrs_to_mean_of_date_vector/2`, `mean_of_date_to_gcrs_vector/2`),
    `Sidereon.Coverage` (`look_angles/3`, `look_angles_detailed/3`),
    `Sidereon.Doppler` (`shift/4`), `Sidereon.Atmosphere` (`density/2,3`),
    `Sidereon.Ephemeris` (`position/4`, `position!/4`), `Sidereon.Eclipse`
    (`check/3`), `Sidereon.Angles` (`compute/3`), `Sidereon.CCSDS.CDM`
    (`encode/1,2`), `Sidereon.Format.TLE` (`encode/1`), and
    `Sidereon.Format.OMM` (`encode/1` for `%Sidereon.Elements{}`).
  - Since 0.9.1: `Sidereon.Bodies` (`sun_az_el/2`, `moon_az_el/2`,
    `moon_illumination/2`, `moon_elevation_deg/2`,
    `find_moon_elevation_crossings/3,4`, `find_moon_transits/3,4`,
    `sun_moon_gcrs_at/1`).
  - Since 0.10.0: `Sidereon.Astro.Almanac` (`seasons/1,2,3`, `seasons!/1,2,3`,
    `moon_phases/1,2,3`, `moon_phases!/1,2,3`, `planetary_events/4,5`,
    `planetary_events!/4,5`, `meridian_transits/3,4,5`,
    `meridian_transits!/3,4,5`, `lunar_solar_eclipses/1,2,3`,
    `lunar_solar_eclipses!/1,2,3`) and `Sidereon.Astro.Observe` (`observe/3,4`,
    `observe!/3,4`, `observe_spk_body/4,5`, `observe_spk_body!/4,5`,
    `observe_spk_body_default/4`, `observe_spk_body_default!/4`,
    `observe_barycentric_state/5,6`, `observe_barycentric_state!/5,6`).
  - Since 0.36.0: `Sidereon.GNSS.Data` (`published_issue_age_minutes/2`,
    `publication_status/2,3` `:now` option).
  - Unreleased 4.7 additions: `Sidereon.EOP`
    (`greenwich_mean_sidereal_time_radians/2,3`, `gcrs_to_itrs_matrix/2,3`),
    `Sidereon.Coordinates` (`teme_to_gcrs_with_tables/3,4`,
    `gcrs_to_itrs_with_tables/3,4`, `itrs_to_gcrs_with_tables/3,4`,
    `to_topocentric_with_tables/4,5`), `Sidereon.GNSS.Almanac`
    (`parse_sem/2,3`, `parse_yuma/2,3`, `satellite_state_at/2`,
    `position_ecef_at/2`), and `Sidereon.GNSS.IgsErp` (`evaluate/2`,
    `evaluate_with_options/2,3`).
  Only `DateTime` values outside UTC (`utc_offset != 0` or `std_offset != 0`)
  change; UTC `DateTime`, `NaiveDateTime`, and tuple inputs retain their exact
  bits.
- Forwarded receiver ellipsoidal `height_m` (default `0.0`) through
  `Sidereon.GNSS.Ionosphere.SlantRequest` (`new/7` takes it; used by
  `Sidereon.GNSS.Ionosphere.ionex_slant_batch/2,3`) as well as scalar
  `Sidereon.GNSS.Ionosphere.ionex_slant_delay/7,8` and
  `Sidereon.GNSS.Ionosphere.ionex_slant_evaluation/7,8,9`, instead of
  hardcoding `0.0` m in the NIF receiver geometry.
- Preserved `t0_j2000_s` and `variance_model` on `Sidereon.GNSS.SBAS.iono_grid/2`
  and `Sidereon.GNSS.SBAS.IonoGrid`.
- Refused unsupported solution-policy, robust, inactive Huber, SP3
  `:galileo_ionosphere`, cross-mode, unknown, and non-keyword options in
  `Sidereon.GNSS.Positioning.solve_with_doppler/4,5`, and returned top-level
  `{:error, _}` instead of nested `{:ok, {:error, _}}` on native boundary
  errors across `Sidereon.Passes.predict/4,5`,
  `Sidereon.Constellation` (`look_angle_arcs/3,4`, `ground_tracks/2,3`,
  `passes/4,5`, `visible_from/3,4`), `Sidereon.Ephemeris.position/4`,
  `Sidereon.solid_earth_tide/7,8`, `Sidereon.solid_earth_pole_tide/7`, and
  `Sidereon.GNSS.RTCM.msm_lli/1`.
- Encoded overflowing binary64 `cost` (`:infinity`) and `cost_delta`
  (`:infinity | :neg_infinity`) in `Sidereon.LeastSquares.least_squares/1,2`
  and `Sidereon.LeastSquares.least_squares_drop_one/1,2` instead of raising
  `ArgumentError` at the NIF boundary.
- Changed the default Huber outer-iteration budget (`:huber_max_iter`) from `5`
  to `100` (matching the engine's `RobustConfig::default()`) and raised the
  option cap from `100` to `10_000` across `Sidereon.GNSS.Positioning`,
  `Sidereon.GNSS.SPP`, `Sidereon.GNSS.StaticPositioning`,
  `Sidereon.GNSS.QC.robust_fde/3,4`, and `Sidereon.GNSS.DGNSS.position/5,6`,
  and forwarded custom Huber parameters (`:huber_k`, `:huber_sigma`,
  `:huber_max_iter`, `:huber_outer_tol_m`) in `Sidereon.GNSS.QC.robust_fde/3,4`.
  Previously, a +300 m pseudorange fault requiring 7–28 outer IRLS solves
  exhausted the 5-iteration default and returned an unconverged fix; it now
  converges under the engine default.
- Forwarded `:ephemeris_type` through `Sidereon.SGP4` element-set marshalling
  so type-4 SGP4-XP TLEs parsed by `Sidereon.parse_tle/2` are refused with
  `{:error, :invalid_input}` across `Sidereon.SGP4`, `Sidereon.Passes`,
  `Sidereon.Constellation`, `Sidereon.Coverage`, `Sidereon.Conjunction`, and
  `Sidereon.look_angle/3,4`.
- Defaulted `:opsmode` to `:improved` (`'i'` operating mode, matching the
  engine default) on the new exact pass and instant look-angle entry points
  (`Sidereon.Passes.predict_exact/4,5`, `predict_exact!/4,5`,
  `predict_exact_with_validity/4,5`, `look_angle_at_instant/3,4`,
  `look_angle_at_instant_with_validity/3,4`, `look_angle_arc_at_instants/3,4`,
  `look_angle_arc_at_instants_with_validity/3,4`,
  `Sidereon.Constellation.exact_passes/4,5`, `exact_passes_detailed/4,5`,
  `look_angle_arcs_at_instants/3,4`, `look_angle_arcs_at_instants_detailed/3,4`,
  and matching `Sidereon` delegates), while keeping released 4.6.0 pass and
  look-angle functions at `:afspc`.
- Accepted `%DateTime{}` (including non-UTC offsets) and isolated overflowing
  integer receiver coordinates per row on `%Sidereon.GNSS.SP3{}` in
  `Sidereon.GNSS.Observables.predict_batch/2,3` and
  `predict_batch_detailed/2,3` when `parallel: false`, and validated call-level
  media options on empty or all-invalid batches in
  `predict_batch_with_media/2,3` and `predict_batch_with_media_detailed/2,3`
  with typed error tuples instead of raw strings.
- Validated ground-station coordinates and microsecond step/tolerance bounds
  before empty-fleet short-circuiting or serial/parallel branching in
  `Sidereon.Constellation.exact_passes/4,5` and `exact_passes_detailed/4,5`.
- Preserved single-side caller covariances (`:primary_covariance_km2` or
  `:secondary_covariance_km2`) in `Sidereon.Conjunction.find_tca_conjunctions/7,8`
  and `screen_tca_conjunctions/7,8` by defaulting only the omitted side to
  `DEFAULT_TCA_POSITION_COVARIANCE_KM2`, instead of replacing both sides with
  defaults whenever one side was omitted.
- Removed the Elixir sub-horizon short-circuit in
  `Sidereon.GNSS.Troposphere.slant_delay/6` and `slant_delay_detailed/6` so
  latitude, meteorology, and epoch validation always run in the engine before
  returning `{:ok, 0.0}` for valid sub-horizon elevations.
- Encoded `:receiver_antenna_corrections` cleanly in
  `Sidereon.GNSS.RTK.solve_rtk_float/1` and `solve_rtk_fixed/1`, refused
  empty receiver PCV grids instead of synthesizing a `(0.0, 0.0)` PCV sample,
  and preserved the engine's `:missing_pcv` and `:invalid_geometry` tags across
  all RTK float, fixed, arc, static-arc, sequential-update, and moving-baseline
  entry points.
- Forwarded precomputed PPP corrections (`:code_bias`, `:solid_earth_tide`,
  `:pole_tide`, `:ocean_loading`, `:phase_windup`, `:satellite_antenna`) in
  single-epoch `Sidereon.GNSS.PrecisePositioning.solve_float/4` and
  `Sidereon.GNSS.PrecisePositioning.RAIM` entry points when enabled while
  short-circuiting to an empty lookup when none are active (preserving
  geocentric `{0.0, 0.0, 0.0}` cold starts), refusing invalid `Bias.Set`
  handles (`{:error, {:invalid_option, :code_bias}}`) and non-SP3 precomputed
  PPP options (`{:error, {:unsupported_option, key}}`), and rescuing native
  argument errors via `Sidereon.NifCall`.
- Validated Huber/robust and meteorology assembly options in
  `Sidereon.GNSS.SPP.solve_spp_from_rinex_obs/2,3`,
  `Sidereon.GNSS.SPP.spp_inputs_from_rinex_obs/2,3`, and
  `Sidereon.GNSS.SPP.spp_inputs_from_rtcm_msm/3,4`, returning typed
  `{:error, {:invalid_option, key}}` or
  `{:error, {:incompatible_options, [:robust, :huber]}}` tuples instead of raw
  arithmetic strings, accepting negative tolerances, silently ignoring `:robust`
  when `huber: true`, or validating inactive `:huber_*` keys when `huber: false`.
- Validated allowed, unknown, and mode-mismatched options (`:force_model`,
  `:space_weather_table`, `:space_weather_policy`, and non-list `opts`) in
  `Sidereon.Drag.estimate_decay/2,3`, `Sidereon.Drag.estimate_decay_with_context/3,4`,
  and `Sidereon.Drag.estimate_decay_with_source_and_context/4,5` without raw
  string errors or uncaught exceptions.
- Refused SP3-only ionospheric options (`:beidou_klobuchar`,
  `:galileo_nequick`, `:sbas_iono_grid`) consistently with
  `{:error, {:unsupported_option, key}}` on `%Sidereon.GNSS.Broadcast{}` across
  `Sidereon.GNSS.Positioning.solve/3,4`,
  `Sidereon.GNSS.Positioning.solve_at_exact_epoch/4,5`,
  `Sidereon.GNSS.QC.fde/3,4`, `Sidereon.GNSS.QC.robust_fde/3,4`, and
  `Sidereon.GNSS.StaticPositioning.solve/2,3`.
- Refused duplicate placement satellite keys (including distinct and
  space-padded spellings such as `"G01"`, `"G1"`, and `"G 1"`) in
  `Sidereon.GNSS.Positioning.SppPlacementOptions.new/1,2` and
  `Sidereon.GNSS.Positioning.solve_with_placement_pseudoranges/4,5` instead of
  silently keeping the last entry.
- Preserved typed `{:code_bias_observable, epoch_index, satellite, field, reason}`
  errors in `Sidereon.GNSS.PrecisePositioning.Kinematic.solve_kinematic_ppp/2,3,4`
  and `Sidereon.GNSS.PrecisePositioning.Kinematic.correct_kinematic_state/5,6,7`
  instead of raising `FunctionClauseError` while decoding string-tagged
  kinematic solver errors.
- Validated `:qzss_clock` directly in `Sidereon.GNSS.DGNSS.position/5,6`,
  refusing unused atmosphere-model selectors (`:troposphere_model`,
  `:galileo_ionosphere`, `:beidou_klobuchar`, `:galileo_nequick`,
  `:sbas_iono_grid`) with `{:error, {:unsupported_option, key}}`, refusing
  inactive `:huber_k`, `:huber_sigma`, `:huber_max_iter`, and
  `:huber_outer_tol_m` keys when `huber: false` with
  `{:error, {:invalid_option, key}}`, and validating `:initial_guess`,
  `:with_geodetic`, and keyword `opts` while preserving the documented no-op
  for meteorology/Klobuchar options.

## [4.6.0] - 2026-12-19

### Added

- IGS satellite metadata SINEX support in `Sidereon.GNSS.SatMetadata`
  (`Svn`, `MetadataEpoch`, `Validity`, `SinexHeader`, `SatelliteIdentifier`,
  `PrnAssignment`, `OrbitalSlot`, `FrequencyChannel`, `SatelliteMass`,
  `CenterOfMass`, `Eccentricity`, `TransmitPower`, `RawBlock`,
  `PrnReassignment`, `SatelliteIdentity`, `SatMetadataError`, and dated
  lookup functions), plus dated constellation catalogs in
  `Sidereon.GNSS.Constellation` (`from_sat_metadata_at/3`,
  `merge_sat_metadata_at/3`, `dated_records/1`, `SatMetadataSource`,
  `DatedRecord`, and `DatedCatalog`).
- GPS LNAV and CNAV broadcast ephemeris fitting in
  `Sidereon.GNSS.BroadcastFit` (`fit_broadcast_ephemeris/4`,
  `broadcast_record_fit_accuracy/3`, `quantize_broadcast_record/1`,
  `gps_cnav_a_ref_m/0`, `gps_cnav_omega_dot_ref_semicircles_s/0`,
  `BroadcastFitMessage`, `BroadcastFitOptions`, `BroadcastFitAccuracy`,
  `BroadcastFitSolution`, `BroadcastFit`, `BroadcastQuantizeError`, and
  `BroadcastFitError`).
- Eclipse seasons and GNSS yaw-turn seasons in `Sidereon.EclipseSeason`
  (`eclipse_seasons/4`, `gnss_turn_seasons/5`,
  `constellation_seasons_serial/4`, `constellation_seasons_parallel/4`,
  `season_geometry/2`, `yaw_rate_beta_limit_rad/2`, `gnss_turn_limits/1`,
  `SeasonOptions`, `SeasonSpan`, `ShadowPass`, `EclipseSeason`,
  `SeasonGeometry`, `TurnLimit`, `GnssTurnLimits`, `YawTurnSeason`,
  `GnssTurnSeasons`, `SatelliteSeasons`, and `SeasonError`).
- Prediction quality and continuity scoring in
  `Sidereon.GNSS.PredictionQuality` (`assess_prediction/5`,
  `prediction_continuity/5`, `PredictionSpan`, `ReceiverGrid`,
  `PredictionQualityOptions`, `LineOfSightErrorStats`,
  `PredictionEpochQuality`, `PredictionCoverage`,
  `SatellitePredictionQuality`, `PredictionQualityReport`,
  `PredictionContinuity`, `PredictionContinuityReport`, and
  `PredictionQualityError`).
- Satellite maneuver, clock-jump, and outage detection, event-free fit arcs,
  and post-event broadcast seeding in `Sidereon.GNSS.SatelliteEvents`
  (`sp3_orbit_events/2`, `sp3_clock_events/2`, `clock_series_jumps/3`,
  `broadcast_events/2`, `post_event_broadcast_seed/4`, `combine/2`,
  `event_free_arcs/2`, `clean_history_after_s/2`, `timeline/2`, `events/1`,
  `events_of/2`, `event_size/1`, `ClockSample`, `GapFitOptions`,
  `Sp3OrbitEventOptions`, `ClockJumpOptions`, `BroadcastEventOptions`,
  `SatelliteEvent`, `UntestedInterval`, `EventFreeArc`, `SatelliteTimeline`,
  `SatelliteEventReport`, `PostEventSeed`, and `SatelliteEventError`).
- Optional-clock ephemeris reads
  (`try_position_optional_clock_selected_at_j2000_s/4`) across every exposed
  ephemeris source (`Sidereon.GNSS.EphemerisSource`, `SP3`, `Broadcast`,
  `PreciseEphemeris`, `Interpolant`, `InterpolantArtifact`,
  `PreciseInterpolantArtifact`, `SSR.CorrectedEphemeris`,
  `SBAS.CorrectedEphemeris`, `Staleness.Sp3Selection`, and
  `SPP.RinexSppSource`), plus
  `Sidereon.GNSS.SSR.try_position_optional_clock_selected_at_j2000_s/6` and
  `Sidereon.GNSS.SBAS.try_position_optional_clock_selected_at_j2000_s/7`.
- Galileo HAS MT1 codec in `Sidereon.GNSS.HAS` (`decode/1`,
  `decode_with_context/2`, `encode/1`, `encode_with_context/2`, `Context`,
  `Message`, `Header`, `MaskBlock`, `GnssMask`, `OrbitBlock`,
  `OrbitCorrection`, `ClockSystem`, `ClockBlock`, `ClockCorrection`,
  `CodeBiasBlock`, `CodeBias`, `PhaseBiasBlock`, `PhaseBias`,
  `PhaseBias.conversion/1`, `PhaseBias.bias_m/1`,
  `has_mt1_reference_j2000_s/2`, `has_validity_interval_s/1`,
  `dcm_multiplier/1`, and all six sentinel constants), plus
  `Sidereon.GNSS.SSR.ingest_has_mt1/5` and `ingest_has_mt1_with_report/5`.
- Frame-tagged ITRF/WGS84 value types and geocentric local basis in
  `Sidereon.Frame` (`ItrfPositionM`, `ItrfVelocityMS`, `Wgs84Geodetic`,
  `FrameValueError`, `geodetic_to_itrf/1`, `itrf_to_geodetic/1`,
  `geocentric_up/1`, `geocentric_east/1`, `geocentric_neu_basis/1`).
- Shared integrity primitives in `Sidereon.Integrity` (`ErrorEllipse2`,
  `IntegrityError`, `error_ellipse_2x2/2`, `error_ellipse_2x2_unit/1`,
  `metric_sigma/2`, `metric_cross/3`, `erfc_inv/1`, `normal_q/1`,
  `normal_q_inv/1`).
- Named numerical kernel tolerances in `Sidereon.Tolerances`.
- Additional state-only orbit determination entry points in
  `Sidereon.OrbitDetermination` (`OrbitArcSpan`,
  `OrientedPreciseEphemerisStateSample`, `tdb_orientation_handle/2`,
  `fit_sp3_precise_orbit_with_initial_state/4`,
  `fit_sp3_precise_orbits/3`, `fit_all_sp3_precise_orbits/2`,
  `fit_precise_ephemeris_sample_orbit_with_initial_state/4`,
  `fit_precise_ephemeris_sample_orbits/3`,
  `fit_precise_ephemeris_state_sample_orbit/3`,
  `fit_precise_ephemeris_state_sample_orbits/3`, and `_with_validity` variants
  for every fit entry point), plus `Sidereon.GNSS.PreciseEphemerisStateSample`
  and `Sidereon.GNSS.SP3.precise_ephemeris_state_samples/1`.
- Standalone geometry observability classifier
  `Sidereon.GeometryQuality.classify/7` and `Sidereon.GeometryQuality.Thresholds`.
- `Sidereon.GNSS.SPP.RinexSppSource` for pairing precise ephemerides with
  broadcast ionosphere/group-delay corrections during RINEX SPP assembly and
  solving.

### Changed

- Two outputs contain the engine version and change with 4.6.0 for identical
  inputs: the scenario results (`engine_version` and, through it,
  `determinism_fingerprint`), and the default NTRIP `User-Agent`, now
  `sidereon/4.6.0`.
- `Sidereon.GNSS.SPP.spp_inputs_from_rinex_obs/3` and
  `solve_spp_from_rinex_obs/3` now accept `SP3` and `RinexSppSource` in
  addition to `Broadcast`, and `rinex_spp_receive_time_scale/1` now accepts
  `RinexSppSource`.
- `Sidereon.GNSS.PrecisePositioning.solve_ppp_auto_init_float/3`,
  `solve_ppp_auto_init_float_with_strategy/4`,
  `solve_ppp_auto_init_fixed/3`, and
  `solve_ppp_auto_init_fixed_with_strategy/4` now accept every exposed
  observable ephemeris source (`SP3`, `Broadcast`, `PreciseEphemeris`,
  `Interpolant`, `InterpolantArtifact`, `PreciseInterpolantArtifact`,
  `SSR.CorrectedEphemeris`, `SBAS.CorrectedEphemeris`, and
  `Staleness.Sp3Selection`).
- `Sidereon.GNSS.RTK.solve_wide_lane_fixed_arc/4` now supports both sequential
  and static wide-lane fixed arc solve modes, alongside
  `solve_wide_lane_fixed_static_arc/4`.
- `Sidereon.GNSS.QC.fde/4` and `robust_fde/4` now expose
  `:min_plausible_radius_m`, `:max_plausible_radius_m`, and
  `:max_converged_residual_rms_m` on `SolutionValidationOptions`.
- The engine dependencies are `sidereon` 4.6.0, `sidereon-core` 4.6.0 and
  `trust-region-least-squares` 0.13.1.

## [4.5.1] - 2026-12-18

### Fixed

- On Windows builds, runtime integer powers in `sidereon-core` and
  `trust-region-least-squares` now evaluate by repeated multiplication instead
  of calling the C library's `pow`. Previously, zonal gravity evaluations and
  orbit fits that use them could differ on Windows by one or two units in the
  last place per term, and robust-loss least-squares fits could differ in their
  last bits. Linux and macOS outputs are unchanged.

### Changed

- The engine dependencies are `sidereon` 4.5.1, `sidereon-core` 4.5.1 and
  `trust-region-least-squares` 0.13.1.

## [4.5.0] - 2026-12-18

### Added

- Ephemeris query time scales: `query_time_scale/1` on `Sidereon.GNSS.SP3`,
  `Sidereon.GNSS.Broadcast`, `Sidereon.GNSS.PreciseEphemeris.Interpolant`
  (accepting SP3, sample-backed, interpolant, memory-mapped and broadcast
  sources) and `Sidereon.GNSS.Staleness.Sp3Selection`, `query_time_scale/3` on
  `Sidereon.GNSS.SSR`, and `query_time_scale/4` on `Sidereon.GNSS.SBAS`.
- RINEX SPP receive time scales and undefined receive-epoch errors:
  `Sidereon.GNSS.SPP.rinex_spp_receive_time_scale/1` (for `Broadcast` and `SP3`
  sources), and `{:error, {:undefined_receive_time, epoch_index, observation_scale, target_scale}}`
  from `Sidereon.GNSS.SPP.spp_inputs_from_rinex_obs/3` and
  `solve_spp_from_rinex_obs/3` when a RINEX receive epoch has no valid label in
  GPS time or the ephemeris time scale.
- Batch and cached GNSS attitude APIs in `Sidereon.GNSS.Attitude`:
  `gnss_attitude_batch/3`, `gnss_attitude_batch_with_turn_timing/4`,
  `GnssAttitudeProvider` (`new/1`, `law/1`, `clear_cache/1`, `attitude/3`,
  `evaluation/3`, `attitude_batch/3`, `evaluation_batch/3`), and
  `OrekitGnssAttitudeProvider.attitude_batch/3`.
- State-only precise-orbit estimator selection in `Sidereon.OrbitDetermination`:
  `OrbitFitEstimator` (`default/0`, `auto/0`, `normalized_qr/0`,
  `trust_region/0`), `OrbitFitOptions` (`default/0`, `trust_region/0,1`), and
  `:estimator` and `:linear_solve` (`:owned_gaussian_first_tie` or
  `:nalgebra_lu`) options on `fit_sp3_precise_orbit/3`,
  `fit_sp3_ecef_precise_orbit/3`, `fit_sp3_ecef_precise_orbits/3`,
  `fit_all_sp3_ecef_precise_orbits/2`, and
  `fit_precise_ephemeris_sample_orbit/3`.
- Split-epoch transmission velocity queries:
  `velocity_selected_at_epoch_query/4` on `Sidereon.GNSS.SP3`,
  `Sidereon.GNSS.Broadcast`, and `Sidereon.GNSS.PreciseEphemeris.Interpolant`,
  `velocity_selected_at_epoch_query/6` on `Sidereon.GNSS.SSR`,
  `velocity_selected_at_epoch_query/7` on `Sidereon.GNSS.SBAS`, and
  `Sidereon.GNSS.Broadcast.record_velocity_at_epoch_query/5` (with optional
  `:iode` for GPS).

### Changed

- The engine dependencies are `sidereon` 4.5.0, `sidereon-core` 4.5.0 and
  `trust-region-least-squares` 0.13.0.
- Default single-point solves use RTKLIB demo5 `pntpos` (`75a2e562`) `estpos`
  iteration for every ephemeris source, with `satposs` placement for broadcast
  ephemerides, RTKLIB `valsol` single-clock GDOP checking (`0 < GDOP <= 30`),
  pre-final-update DOP reporting, and RTKLIB `estpos` / `raim_fde` for
  non-robust broadcast `Sidereon.GNSS.QC.fde/4`. `Sidereon.GNSS.QC.raim/2` and
  `Sidereon.GNSS.QC.raim_for_solution/2` on a
  `Sidereon.GNSS.Positioning.Solution` under `weights: :solution` use the last
  pre-update `estpos` residuals and RTKLIB reverse dot-product order.
- `Sidereon.GNSS.Positioning.solve_with_doppler/5` uses RTKLIB demo5
  `estvel` with single-precision Doppler, a 1 Hz error model, the Earth
  rotation term in range-rate residuals, and split-epoch satellite velocity
  evaluation across broadcast, SP3, SSR and SBAS sources.
- Multi-epoch `Sidereon.GNSS.StaticPositioning.solve/3` and
  `Sidereon.SourceLocalization` follow SciPy 1.18.0 dense trust-region
  reflective iteration with netlib contraction disabled, updated SVD rank/GDOP
  tests, and updated covariance evaluation.
- State-only precise-orbit fits in `Sidereon.OrbitDetermination` default to
  `OrbitFitEstimator.auto/0` (Orekit 13.1.10 normalized Gauss–Newton QR with
  DP853 and trust-region fallback), and `OrbitFitOptions` defaults `abs_tol` to
  `1.0e-9` and `rel_tol` to `1.0e-12` to match `sidereon-core`. Normalized QR
  orbit-parameter fits use each sample's stored TDB epoch at observation times
  and retain split TT in drag partials.
- `Sidereon.Encounter.frame/4`, `Sidereon.Encounter.encounter_plane_covariance/2`,
  and `Sidereon.Collision` (`probability/2`, `probability_equal_area/1`,
  `probability_numerical/1`, `probability_alfano_2005/1`) use Orekit 13.1.10
  `DefaultEncounterLOF` rotation, Hipparchus 4.0.3 matrix products and
  eigensolver, and Orekit `Alfano2005` adaptive Simpson order.
  `Sidereon.Collision.probability/2` and `Sidereon.Conjunction` continue to
  default `:method` to `:equal_area`.
- `Sidereon.Conjunction` TCA finder options (`:coarse_step_seconds` and
  `:time_tolerance_seconds`) default to `0.0`, selecting Skyfield 1.54 TEME
  range minima by default (a positive step or tolerance selects the fixed-step
  scan).
- RINEX single-point assembly (`Sidereon.GNSS.SPP.spp_inputs_from_rinex_obs/3`
  and `solve_spp_from_rinex_obs/3`) converts receive epochs from the
  observation file's declared time system to GPS time for broadcast/ionosphere
  models and to the ephemeris source's query time scale.
- `Sidereon.GNSS.SBAS.sbas_protection_levels/3` evaluates weighted normal
  equations, ENU projection and horizontal eigendecomposition in NumPy/SciPy
  netlib order and rejects rank-deficient weighted designs.
- Hatch smoothing (`Sidereon.GNSS.CarrierPhase.smooth_code/2` and
  `Sidereon.GNSS.CarrierPhase.smooth_iono_free_code/2`) follows Orekit
  `HatchFilter` single-division arithmetic.
- Newly written version 3 memory-mapped interpolant stores for GPS-labelled SP3
  products with default interpolation use time-scale tag 12 and require a
  reader newer than 4.4.0; earlier stores remain readable.
- SP3 gap selection serves queries beside a short run from an adjacent complete
  11-node run within one nominal spacing, and IONEX/Klobuchar/time-scale/frame
  routines inherit core 4.5.0 overflow recovery and leap-label handling.

### Fixed

- `Sidereon.GNSS.SP3.interpolate/4` and
  `Sidereon.GNSS.PreciseEphemeris.Interpolant.states_at_j2000_s/4` with
  `extrapolate: false` now compute source-epoch bounds directly for
  nanosecond-backed sample series and preserve exact F11.8 grid ticks when
  recovering civil epoch fractions, avoiding false out-of-range refusals at
  product endpoints.
- The docs of `Sidereon.GNSS.PreciseEphemeris.from_samples/2` and
  `Sidereon.GNSS.PreciseEphemeris.Interpolant.from_samples/2` state the sample
  rule that 4.4.0 applies, which the 4.4.0 notes left out. At least one
  satellite needs two or more samples. A satellite with a single sample joins
  the shared epoch axis, and its states are gaps.
  `{:single_sample_satellite, id}` means that no satellite has two samples, and
  it names the first satellite supplied in constellation order GPS, GLONASS,
  Galileo, BeiDou, QZSS, NavIC, SBAS, then by PRN. 4.3.0 refused any satellite
  with a single sample.
- The 4.4.0 notes also left out that `Sidereon.GNSS.SP3.precise_ephemeris_samples/1`
  omits a record whose position carries an SP3 text sentinel such as
  `999999.999999`. 4.3.0 extracted that record.
- The docs of `Sidereon.GNSS.PreciseEphemeris.Interpolant.open/1` describe
  stores of versions 1 and 2, written by releases before 4.4.0, where the 4.4.0
  notes said only that earlier stores remain readable. Their clocks keep the
  stored per-arc cubic splines rather than the linear clocks of `from_sp3/1`.
  An arc of three nodes, or of four or more nodes whose last two intervals
  differ, can be refitted when the store opens and change in its last bits.
  `extrapolate: false` has no effect on these stores, which keep no product
  epoch grid. Parse the SP3 product again and write a new store to read linear
  clocks.

## [4.4.0] - 2026-12-14

### Added

- RTKLIB demo5 relative positioning for static and kinematic baselines:
  `Sidereon.GNSS.RTK.RtklibRelpos` (`new/1`, `update/2`, `valid_satellite/3`,
  `state/1`, `covariance/1`, `fixed_state/1`, `fixed_covariance/1`,
  `position_ecef_m/1`, `base_ecef_m/1`, `status/1`, `satellites/1`, `ratio/1`,
  `fix_count/1`, `relative_epochs/1`, `rtklib_maxsat/0`,
  `rtklib_satellite_number/2`, and `rtklib_satellite_system/1`),
  `RelposOptions`, `RelposStatus` (`rtklib_code/1`, `from_rtklib_code/1`),
  `RelposObservation`, `RelposRoverFix`, and `RelposEpoch`. `update/2` returns
  a new filter and leaves its argument unchanged. `RelposOptions.default/0`
  returns RTKLIB's `prcopt_default` values. `new/1` refuses their receiver
  dynamics and GLONASS fix-and-hold, so set `dynamics: false` and a
  `glonass_ambiguity_mode` of `:off` or `:on`.
- `Sidereon.GNSS.PrecisePositioning.ppp_filter_update/5` applies the RTKLIB
  demo5 PPP measurement update to flat column-major inputs and returns the
  float state and full covariance.
- `Sidereon.GNSS.PrecisePositioning.Prep.try_split_float_cycle_slip_epochs/2`
  returns the first carrier-phase detector error when tagging float PPP arcs.
- `Sidereon.Geodesic.direct_detailed/4` and `inverse_detailed/4`, also
  available as `Sidereon.geodesic_direct_detailed/4` and
  `Sidereon.geodesic_inverse_detailed/4`, return the auxiliary arc `a12_deg`,
  reduced length `m12_m`, and geodesic scales `scale12` and `scale21`.
- `Sidereon.GNSS.Geometry.try_dop_rtklib/2` reports too few satellites and
  singular geometry as errors.
- `Sidereon.ocean_tide_loading_arg2/7` evaluates the IERS 11-constituent ARG2
  model that `Sidereon.ocean_tide_loading/7` used in 4.3.0.
- `Sidereon.GNSS.Time.try_find_leap_seconds/1`, `utc_to_tai_jd/1`, and
  `tai_to_utc_jd/1`, also delegated from `Sidereon`. The lookup covers UTC
  from 1960-01-01. The conversions follow ERFA 2.0.1 `eraUtctai` and
  `eraTaiutc` and keep the order of the two Julian-date parts.
- `Sidereon.GNSS.RTCM.to_broadcast_record/2` converts a GLONASS RTCM 1020
  message to a `Sidereon.GNSS.Broadcast.GlonassRecord` in SI units, placing
  its reference and frame times within half a day of the GPST reception
  epoch. `GlonassRecord` gains `epoch_utc_j2000_s`, `stated_freq_channel`,
  `message_frame_time_s`, `age_days`, `status_flags`,
  `l1_l2_group_delay_field_s`, `urai`, and `health_flags`.
- `Sidereon.GNSS.SPP.spp_inputs_from_rtcm_msm/4` assembles RTCM MSM field maps
  into broadcast single-point inputs. The caller supplies a function from
  system letter and raw MSM epoch time to J2000 receive seconds and a civil
  label. Simultaneous observations from different reference stations give
  separate rows.
- The `:galileo_ionosphere` option (`:gps_klobuchar` or `:nequick_g`) on
  `Sidereon.GNSS.SPP.spp_inputs_from_rinex_obs/3`,
  `spp_inputs_from_rtcm_msm/4`, `solve_spp_from_rinex_obs/3`,
  `Sidereon.GNSS.Positioning.solve_broadcast/4`,
  `Sidereon.GNSS.StaticPositioning.solve/3`, and the `Sidereon.GNSS.SBAS`
  broadcast solves. Assembled inputs carry `galileo_ionosphere` and
  `galileo_nequick`. With `:nequick_g` and the ionosphere corrected, an epoch
  with Galileo pseudoranges and no GAL coefficients in effect returns
  `{:error, {:missing_galileo_nequick_coefficients, epoch_index}}`.
- `Sidereon.Propagator.IntegrationMethod` gains `:automatic`.
- `Sidereon.GNSS.SP3.civil_epochs_j2000_seconds/1`, and the `:epoch_grid` and
  `:extrapolate` options of `Sidereon.GNSS.SP3.interpolate/4` and
  `Sidereon.GNSS.PreciseEphemeris.Interpolant.states_at_j2000_s/4`. For UTC
  products, `Sidereon.GNSS.SP3.position/4` accepts leap labels such as
  `{{2016, 12, 31}, {23, 59, 60.25}}` and supports `:extrapolate`.

### Changed

- The engine dependencies are `sidereon` 4.4.0, `sidereon-core` 4.4.0
  and `trust-region-least-squares` 0.12.0.

- `Sidereon.Propagator.IntegratorOptions` defaults to `method: :automatic`,
  and the `:integrator` option defaults to `:automatic`. Adaptive state and
  variational propagation use Dormand–Prince 8(5,3) with Orekit 13.1.10's
  `NumericalPropagator` configuration, where 4.3.0 used Dormand–Prince 5(4).
  `abs_tol` is the position tolerance in kilometres. An automatic request with
  `dense_output: true` uses Dormand–Prince 5(4), as do `integrator: :dp54`
  and `method: :dormand_prince_54`. States, step counts, transition matrices,
  parameter sensitivities, covariance ephemerides, reentry estimates, and
  state-only orbit fits change. Core: `IntegratorOptions::default().method`
  and `IntegrationMethod::Automatic`.
- An explicit `:dormand_prince_853` integrates in SI with the same
  configuration, in propagation and in column-scaled fits.
  `propagate_to_with_context/3` returns an `:invalid_input` propagation error
  for an explicit DP853 dense interpolant request. State-only propagation
  still supports explicit DP853. Core `IntegrationMethod::DormandPrince853`
  and `propagate_to_with_additional_forces`.
- Covariance transport forms `Φ (P Φᵀ)` without averaging mirrored entries
  and samples transition matrices from the same arc as the node states. RTN
  rotations, RTN covariance transforms, relative states, and the radial,
  along-track and cross-track fit residuals use Orekit's QSW frame. Core:
  `Covariance6::propagate_with_stm`, `rtn_to_eci_rotation`,
  `eci_to_rtn_covariance6`, and `relative_state`.
- The analytic Sun and Moon follow RTKLIB demo5 `sunpos_eci` and
  `moonpos_eci`. Third-body accelerations, eclipse fractions, radiation
  pressure, solid Earth tides, and GNSS attitude sampling can change in their
  last bits. Core: `sun_moon_eci`.
- IAU 2000A nutation, Greenwich sidereal time, and the default TEME/GCRS and
  GCRS/ITRS transforms follow Skyfield 1.54's summation order and units. Look
  angles, ground tracks, visibility, and TCA states change in their last bits.
  Constellation visibility can return different azimuths, elevations and ranges.
  Core: the IAU 2000A nutation, default TEME/GCRS transform, and IAU 1982
  Greenwich sidereal angle entries.
- SPK observations use split TDB, Skyfield 1.54's deflection, aberration and
  true-of-date rotation. SPK-backed seasons, Moon phases, planetary events,
  lunar eclipses, and meridian transits use Skyfield's searches. Core: the
  full SPK observation entry, `almanac::seasons`,
  `almanac::lunar_solar_eclipses`, and `almanac::meridian_transits`.
- Default pass searches in `Sidereon.predict_passes/5`, `Sidereon.Passes`, and
  `Sidereon.Constellation` use Skyfield 1.54's orbital-period sampling and
  refine rise, culmination and set to 0.5 seconds. `:step_seconds` is the
  maximum sampling interval and defaults to `4320`, where it was a `60` second
  scan step. Core: `find_passes`.
- `Sidereon.Geodesic.direct/4` and `inverse/4` follow GeographicLib 2.2,
  which also moves geofence distances, containment and crossing events.
  Core: `geodesic_direct` and `geodesic_inverse`.
- `Sidereon.Geoid` undulations and height conversions use PROJ 9.3.0's
  radian indexing and separate multiply-add interpolation on every grid.
  Bilinear DTED terrain heights follow GDAL 3.10.3. Core: the `GeoidGrid`
  PROJ entries and the bilinear DTED entry.
- Pre-1972 TAI−UTC is ERFA 2.0.1 `eraDat`'s. UTC labels before 1960-01-01
  return an error from time-scale conversion, reduced-orbit fits, solid Earth
  tides, Earth orientation, and TCA screening. Core: the pre-1972 TAI-UTC
  entry and `TimeScales::from_utc`.
- Orbital element and anomaly conversions, Kepler propagation, equinoctial
  sets, and the `fit_tle` seed follow Vallado's reference code, with `1e-10`
  circular, equatorial and parabolic limits where they were `1e-8`. The
  arithmetic can also change Cartesian states and individual classical elements
  away from those limits. Core:
  `rv2coe` and `coe2rv`, `solve_kepler`, `eccentric_to_mean`,
  `propagate_kepler`, `coe2eq`, and the `fit_tle` seed entry.
- `Sidereon.Lambert` Battin transfers use Vallado's arithmetic and degeneracy
  checks, which can change both endpoint velocities. `Sidereon.IOD` Gibbs,
  Herrick–Gibbs and Gauss angles-only use Netlib products. Gauss uses pivoted
  LU, refines the largest positive real root and uses Vallado's range
  reconstruction order, which can change the middle position and velocity.
  Core `lambert::battin`, `iod::gibbs` and `iod::gauss_angles`.
- Clohessy–Wiltshire propagation, Doppler shift and range rate, angular
  separation, position angle, and parallactic angle follow their Vallado,
  Skyfield 1.54 and ERFA 2.0.1 references. Core: `cw_propagate`,
  `range_rate_and_ratio`, `angles::angular_separation`, and
  `parallactic_angle_deg`.
- Space-weather Ap history and centered 81-day flux follow Orekit 13.1.10
  `CssiSpaceWeatherData`, which can change table-driven drag. Core:
  `SpaceWeatherTable::ap_array_at` and `SpaceWeatherTable::sample_at`.
- `Sidereon.LeastSquares` trust-region reflective solves use SciPy's
  iteration with netlib numerics and also solve systems with fewer residuals
  than parameters. Costs and covariances use NumPy's summation order and
  SciPy's SVD arithmetic. Default SPP solutions and reduced-orbit fits can
  change with the thin-SVD path. Core: `astro::math::least_squares::solve_trf`,
  `cost`, and the `NetlibNumerics` thin SVD entry.
- Reduced-orbit ECEF positions, velocities and drift rotate the metre-based
  state directly and sum squared errors pairwise. Core: the reduced-orbit
  ECEF entry.
- Parsed SP3 positions in `Sidereon.GNSS.SP3.position/4` and `interpolate/4`,
  and in interpolants from
  `Sidereon.GNSS.PreciseEphemeris.Interpolant.from_sp3/1`, use RTKLIB
  `pephpos`: eleven-epoch Neville interpolation after Earth-rotation
  correction, with up to 900 seconds of extrapolation. Product clocks
  interpolate linearly and hold their edge values, replacing the per-arc cubic
  spline. Core: `Sp3::position`, the parsed SP3 product clock entry, and
  `PreciseEphemerisInterpolant::from_sp3`.
- SP3 and precise-interpolant satellite velocity is RTKLIB `peph2pos`'s 1 ms
  forward difference in place of the central half-second difference, which
  moves range rate and Doppler by a few tenths of a millimetre per second.
  Core: `ObservableEphemerisSource::velocity_at_j2000_s`.
- SP3 and precise-interpolant measurement variances are RTKLIB `pephpos`'s.
  A product without accuracy codes can have nonzero variance, which changes
  SPP and static weights. Core: `EphemerisSource::ephemeris_variance_m2`.
- Sample-backed precise sources and their interpolants use the shared SP3
  epoch axis and RTKLIB linear clocks. Positions, clocks and ranges agree with
  the parsed product when the same epochs and records contribute and the
  interpolation options agree. A missing clock at an interval endpoint gives
  no clock estimate. Samples retain finite clock offsets in seconds even when
  conversion to microseconds would overflow. GPS stores use version 3 and
  UTC/GLO stores use version 6.
  Earlier stores remain readable. Core `PreciseEphemerisSamples` and
  `PreciseEphemerisInterpolant`.
- UTC and GLO SP3 interpolate across civil leap boundaries, with the GLO leap
  at 03:00 GLO time. In `Sidereon.GNSS.SP3.epochs_j2000_seconds/1` a leap
  record takes the scalar timestamp of the following civil boundary. SP3
  continuity inspection tracks the nodes the default evaluator reads. Core:
  the UTC SP3 leap-label entry, the SP3 GLO epoch entry,
  `Sp3::epochs_j2000_seconds`, and `check_continuity`.
- `Sidereon.GNSS.RINEX.Clock.clock_s/3` interpolates as RTKLIB `pephclk` and,
  for products with at least two epochs, holds a satellite's edge bias for up
  to 900 seconds when the satellite has a record at that edge. 4.3.0 returned
  `{:error, :no_clock}` there. Core: `RinexClock::clock_s`.
- `Sidereon.GNSS.Observables` predictions read every light-time state from
  the record selected at the reception epoch, form range and line of sight
  with RTKLIB `norm` and `geodist`, and take azimuth and elevation from RTKLIB
  `satazel`. Broadcast records can switch in the flight-time window after a
  selection boundary. Core: the three `predict` entries on record selection,
  geometric range, and azimuth and elevation.
- Broadcast velocities use RTKLIB `ephpos`'s 1 ms step from the epoch's whole
  second and fraction. RTCM 1019, 1041, 1042, 1044, 1045 and 1046 records use
  RTKLIB's scale constants. CNAV and CNAV-2 positions and clocks follow Orekit
  13.1.10. Core: the broadcast satellite velocity, RTCM broadcast record, and
  `satellite_state_cnav` entries.
- SSR-corrected states use RTKLIB `satposs` transmit-state evaluation, hold
  one high-rate clock per satellite, and take the satellite body axes for the
  centre-of-mass antenna correction from the Earth-fixed Sun direction. SSR
  VTEC follows BNC 2.13.7. Core: `SsrCorrectedEphemeris` and
  `SsrVtecMessage::evaluate`.
- SBAS fast corrections expire after 30 seconds including system latency, and
  long-term corrections after 1,800 seconds from their reference epoch, where
  both expired after 360 seconds. An explicit `:max_staleness_s` sets a common
  limit. Corrected clocks follow RTKLIB `sbssatcorr` without the range-rate
  term, the ionospheric grid follows `sbsioncorr` with one IODI per band, and
  a satellite the active PRN mask does not list has no correction. Core: the
  `sbsfastcorr` and `sbslongcorr` expiry entry, `SbasIonoGrid::slant_delay_m`,
  `SbasCorrectionStore::ingest`, and the `sbssatcorr`, UDREI and PRN mask
  entries.
- Single-point, static, and Doppler positioning place transmit epochs with
  two RTKLIB `timeadd` operations, form range, line of sight, azimuth and
  elevation as RTKLIB `geodist` and `satazel`, whiten by pseudorange standard
  deviation, and apply RTKLIB's scaled-pivot step. Positions, clocks,
  residuals, variances, DOPs, iteration counts, fault detection, and fusion
  fed by these fixes change. Core: `RangeRecipe::RtklibSatpossPseudorange`,
  the whitening entry, and the single-point `geodist` and `satazel` entries.
- Galileo pseudoranges in broadcast single-point solves take the GPS
  Klobuchar delay by default, where inputs with GAL coefficients took the
  compact Galileo model. Select `galileo_ionosphere: :nequick_g` for the JRC
  NeQuick-G slant delay. Core: the single-point Galileo Klobuchar entry and
  `GalileoIonosphereModel`.
- RINEX single-point assembly keeps seconds of day and day of year within the
  receive day at the end of a civil day or during a leap second. Core:
  `spp_inputs_from_rtcm_msm`.
- Static positioning uses the trust-region reflective solver for the receiver
  state and SVD for the covariance. Velocity least squares in
  `Sidereon.GNSS.Positioning.solve_with_doppler/5` uses the RTKLIB normal
  equations and returns their full inverse in velocity and clock-drift units.
  Exact-epoch DGNSS base corrections share the placed pseudorange geometry.
  Core: `covariance_from_jacobian`, the standalone velocity least squares
  entry, and the exact-epoch DGNSS entry.
- `Sidereon.GNSS.Ionosphere.klobuchar_delay/7` is RTKLIB `ionmodel` bit for
  bit. Radian-to-semicircle conversion, local-time wrapping and the slant
  factor can change standalone delays. RTKLIB's 2004 coefficients apply when
  all eight supplied coefficients are zero. The variance on carriers other
  than L1 follows RTKLIB `ionocorr`.
  Core: the `atmosphere::klobuchar` entries.
- `Sidereon.GNSS.Ionosphere.nequick_g_stec/2` and `nequick_g_delay/3` follow
  the JRC NeQuick-G 0.1 reference and evaluate the frequency-dependent delay
  ratio once. Near-vertical rays can change by several TECU. Core:
  `nequick_g_stec_tecu`.
- IONEX slant delays follow RTKLIB demo5 `iontec` and use the receiver height
  for the pierce point and obliquity factor. RTKLIB's interpolation and mapping
  arithmetic can change the last bits of standalone delays, including at sea level.
  `Sidereon.GNSS.Ionosphere.ionex_slant_delay/7` uses a height of zero
  metres. Core: the two IONEX slant delay entries.
- Saastamoinen zenith delay and Niell mapping follow RTKLIB `tropmodel` and
  `tropmapf`. Core: `tropo_zenith` and `tropo_mapping`.
- `Sidereon.GNSS.IonosphereFree.iono_free_phase/4` uses both RTKLIB
  squared-frequency coefficients. For two nonzero phases,
  `iono_free_phase_cycles/4` converts to metres in RTKLIB PPP's order.
  Melbourne–Wübbena and geometry-free slip detection use RTKLIB's
  measurements, which can change RTK and PPP arc splits and fixed
  ambiguities. LAMBDA reports RTKLIB's residuals, ratio and tie order. Core:
  the ionosphere-free entry, the Melbourne–Wübbena entry, and
  `ils::lambda_ils_search`.
- Carrier-fixed reference-station RTK can return different ambiguity ratios,
  fixed positions, baseline vectors and position covariances. The RTKLIB
  ionosphere-free coefficients and phase-conversion order feed the baseline
  measurements, and `ils::lambda_ils_search` supplies the ambiguity residuals
  and ratios.
- `Sidereon.GNSS.Geometry` visibility and default DOP use RTKLIB's receiver
  frame with satellite positions at reception. Weighted, multi-system and
  single-clock DOP invert the normal matrix as NumPy's `linalg.inv` does and
  return finite values for full-rank geometries 4.3.0 reported as singular.
  `dop_rtklib/2` returns zero DOPs for a NaN elevation mask. Core:
  `geometry::visible`, the multi-system and single-clock DOP entries, and
  `dop_rtklib`.
- A receiver without a local frame, at or within about `4.7e-10` m of the
  geocentre, returns `{:error, :invalid_geometry_input}` from visibility, DOP,
  series and pass queries, and `azimuth_elevation_rtklib/2` returns the tagged
  error of `try_azimuth_elevation_rtklib/2`. Core: the `-RE_WGS84` local frame
  entry.
- Brown protection levels and fault-free accuracy bounds use single-clock DOP
  geometry and a pivoted linear solve. Confidence ellipses, horizontal and
  spherical error radii, and normality statistics follow NumPy and SciPy 1.18.
  MIDAS velocities use SciPy's normal-scaled median absolute deviation. Core:
  the single-clock DOP entry, `error_ellipse_2x2`, `error_metrics`,
  `quality::normality`, `integrity::normal_q`, and `estimation::mad_spread`.
- `Sidereon.ocean_tide_loading/7` evaluates RTKLIB HARDISP in place of ARG2.
  The pole tide follows RTKLIB demo5 `tide_pole`. Zenith-only antenna phase
  centre variations interpolate as RTKLIB `interpvar`. Core:
  `tides::ocean_tide_loading`, `solid_earth_pole_tide`, and `Antenna::pcv`.
- External-products scenario digests computed by 4.3.0 no longer match and
  have to be fingerprinted again. The scenario output's determinism fingerprint
  also includes the engine version. Core `scenario_source_transcript_fingerprint`
  and `SyntheticObservationSet::determinism_fingerprint`.

### Fixed

- Scalar state and range requests use J2000 seconds in the source time scale
  for parsed, sample-built, cached and reopened sources. A scalar that uniquely
  identifies an ordinary UTC or GLO node on the source-scale grid uses the
  stored epoch. On the `:sp3_civil` grid, scalars that uniquely identify a
  UTC or GLO record use its epoch in parsed, cached and reopened products,
  including fractional UTC records before 1960.
- SP3 civil coverage checks retain the precision of the query through the
  product boundaries. UTC queries validate leap labels against the civil day.
- SP3 ephemeris sampling and default batch interpolation report gaps outside
  the retained product span. With `extrapolate: false`, interpolant batches
  report the same gaps for parsed products, cached interpolants and reopened
  stores with a retained product epoch grid. Fractional UTC endpoints from
  `SP3.epochs_j2000_seconds/1` are included after reopening a store.
- Checked RTKLIB DOP rejects coplanar sight lines. PPP updates reject singular
  innovations and negative posterior variances, reporting the affected state
  index for a negative variance. ARG2 retains finite displacements at large
  station radii.
- Undefined receiver geometry and ocean loading return errors to the caller.
  Numeric fields outside their representable ranges return tagged errors in
  checked date, geodesic, geometry and positioning calls. Two-part time
  conversions return a tagged error for malformed dates.
- Relative-positioning inputs validate PRNs, carrier values and satellite
  counts before narrowing. RTCM 1020 broadcast conversion checks orbit, clock,
  age and accuracy fields against their wire widths. RTCM MSM assembly checks
  field widths and UTC labels, including skipped civil times, before deriving
  correction inputs.
- Stateful GNSS attitude evaluation preserves the count of initial and cached
  results regardless of lock order.

## [4.3.0] - 2026-12-03

### Added

- RTKLIB-exact entry points: `Sidereon.GNSS.Time.RtklibEpoch`,
  `Sidereon.GNSS.SP3.position_rtklib/3`,
  `Sidereon.GNSS.SP3.transmit_state_rtklib/4`,
  `Sidereon.GNSS.Positioning.solve_rtklib/4`, `RtklibSppOptions`,
  `RtklibFaultExclusion`, `RtklibSppSolution`, `RtklibSppError`,
  `Sidereon.GNSS.Geometry.azimuth_elevation_rtklib/2`,
  `Sidereon.GNSS.Geometry.try_azimuth_elevation_rtklib/2` for tagged errors
  on undefined angles,
  `Sidereon.GNSS.Geometry.dop_rtklib/2`, and
  `Sidereon.ocean_tide_loading_rtklib/7`.
- ARAIM algorithm selection and per-mode status inspection:
  `Sidereon.GNSS.ARAIM.AraimAlgorithm`, `FaultModeStatus`,
  `AraimDetailedResult`, `araim_with_algorithm/4`, and `araim_detailed/4`.
  The `:maast_automatic` algorithm derives the maximum fault order from
  event probabilities and the unmonitored-risk threshold.
- Compensated extreme-tail and Cephes chi-square quantile functions:
  `Sidereon.GNSS.QC.chi2_inv_accurate/2`, `chi2_isf_accurate/2`,
  `chi2_inv_cephes/2`, and `chi2_isf_cephes/2`.
- GNSS attitude turn timing and stateful Orekit evaluation:
  `Sidereon.GNSS.Attitude.TurnTiming`, `gnss_attitude_with_turn_timing/4`,
  `GnssAttitudeEvaluation` (with optional `nominal_yaw_rad`,
  `orbit_angle_rad`, and `dyb`), `GnssAttitudeLaw.galileo_iov_yaw_rate/1`, and
  the mutex-serialized stateful resource `OrekitGnssAttitudeProvider`.
- Orekit SI eclipse and cannonball SRP entry points:
  `Sidereon.Eclipse.orekit_earth_lighting_ratio_m/3`,
  `orekit_moon_lighting_ratio_m/3`,
  `orekit_earth_moon_lighting_ratio_m/4`,
  `orekit_earth_moon_shadow_fraction_m/4`,
  `Sidereon.Forces.SolarRadiationPressure.with_pressure_and_spacecraft/5`, and
  `acceleration_with_orekit_eclipse_m/4`.
- Frame and Earth-orientation additions:
  `Sidereon.Coordinates.gcrs_to_mean_of_date_vector/2`,
  `mean_of_date_to_gcrs_vector/2`, `itrs_to_topocentric_skyfield/2`,
  `Sidereon.Iau2006Rotation` (`new/3`, `from_utc/3`, `gcrs_to_cirs_matrix/1`,
  `cirs_to_itrs_matrix/1`, `to_itrs/2`, `to_gcrs/2`), and
  `Sidereon.Iers2010EarthOrientationProvider.EarthOrientationHandle`
  for reusable `itrf_to_gcrf_position_m/2` transforms and value comparison
  with `equal?/2`. Obtain a handle with `orientation_handle_at_utc_mjd/3`
  or `orientation_handle_at_tdb_seconds/2`.
- Brouwer–Lyddane Orekit periodic terms:
  `Sidereon.Propagator.Analytic.BrouwerLyddanePropagator.new_with_orekit_terms/4`,
  `from_mean_elements_with_orekit_terms/4`,
  `brouwer_lyddane_mean_elements_with_orekit_terms/3`, and
  `brouwer_lyddane_osculating_elements_with_orekit_terms/2`.
- Degree-2+ SI spherical-harmonic perturbation evaluation via
  `Sidereon.Forces.SphericalHarmonicGravity.body_fixed_perturbation_at_si/3`.
- Orbit scoring extensions: `Sidereon.OrbitScoring.tnw_components/3`,
  `score_orbit_with_earth_orientation/5` for inertial GCRF scoring with an IERS
  2010 provider, `score_orbit_with_hermite_reference/4` for an Earth-fixed
  Hermite reference, and the `:earth_orientation` error kind on `OrbitScoreError`.
- Orbit-parameter fit estimator selection and formal covariance APIs:
  `Sidereon.Propagator.IntegrationMethod`, `IntegratorOptions.method`,
  `Sidereon.OrbitDetermination.Parameters.NormalizedQrOptions`,
  `OrbitParameterEstimator`, `OrbitParameterFitOptions.estimator`,
  `FormalOrbitParameterCovariance`, `FormalOrbitParameterFit` (`sigma/2`,
  `correlation/3`, and `evaluations` including the seed evaluation for
  normalized QR and `nil` for column-scaled fits),
  `fit_inertial_orbit_parameters_with_formal_covariance/3`,
  `fit_inertial_orbit_parameters_with_formal_covariance_and_validity/4`,
  `fit_sp3_ecef_orbit_parameters_with_formal_covariance/3`, and
  `fit_sp3_ecef_orbit_parameters_with_formal_covariance_and_validity/4`.
- Reduced-orbit trust-region fitting and direct GCRS evaluation:
  `Sidereon.GNSS.ReducedOrbit.ReducedOrbitElements`, `elements/1`,
  `fit_gcrs_trust_region/4`, and `position_velocity_gcrs_at_offset/3`.

### Changed

- Engine update to `sidereon` 4.3.0 and `sidereon-core` 4.3.0.
- GCRS-to-mean-of-date rotation and the analytic Sun and Moon ephemerides use
  split TT with EME2000 bias and IAU 2006 precession. The true-of-date rotation
  also applies IAU 2000A nutation. GCRS-to-ITRS uses Skyfield's celestial factors.
- Eckstein–Hechler follows Orekit 13.1.10 arithmetic, preserves supplied
  inclinations, and accepts mean semi-major axes below the reference radius.
- Spherical-harmonic gravity and solid Earth tides follow Orekit 13.1.10 SI
  recursion and summation order.
- `Sidereon.OrbitScoring.score_orbit/4` with the default `:inertial` triad uses
  a Hermite SP3 reference interpolant through up to 11 records and an IERS 2010
  transformation to GCRF with zero daily EOP corrections and direct subdaily
  tidal corrections. UTC prediction horizons use elapsed SI seconds when the
  orbit source supplies its UTC prediction origin.
- `Sidereon.GNSS.QC.chi2_inv/2` and `chi2_isf/2` default to portable Cephes
  incomplete-gamma inverses with compensated fallback, updating downstream
  RAIM/FDE, PPP RAIM, and EKF/UKF/fusion gates. ADD monitor thresholds and
  reliability MDBs use the Cephes normal quantile.
- `Sidereon.GNSS.ARAIM.araim/3` defaults to the MAAST 0.4 baseline MHSS
  algorithm (`:conservative`) with the caller's `max_fault_order`.
  `:add_first_pass` selects the ADD v3.0 equations.
- GNSS nominal yaw uses Orekit 13.1.10 vector-pair rotation in `[-pi, pi]`,
  and selected published yaw constants use Hipparchus `FastMath.toRadians`
  values. The default turn timing is geometric.
- `itrs_to_topocentric` and its downstream observation/almanac callers use
  Skyfield's station coordinates and angle formulas.
- Default SPP solves and reduced-orbit fits use SciPy's unbounded
  trust-region reflective formulation with Reference BLAS/LAPACK 3.12.1.
- `OrbitParameterFitOptions` defaults to normalized-driver Gauss–Newton with QR
  and Dormand–Prince 8(5,3) (DP853), reproducing Orekit 13.1.10 with equivalent
  inputs and force models. The default `max_iterations` is 40.
  `OrbitParameterFit.iterations` counts Gauss–Newton steps.
- Both orbit-parameter estimators honour an explicit `integrator_options.method`.
  With the method unset, `integrator: :rk4` selects RK4. Otherwise normalized QR
  uses DP853 and column-scaled uses Dormand–Prince 5(4). To select the 4.2.0
  algorithm, set `estimator: :column_scaled`, `integrator: :dp54`,
  `integrator_options: IntegratorOptions.default()` and `max_iterations: 25`.
- Solar radiation pressure, J2 gravity, VMF1 troposphere mapping, and station
  tides adopt updated reference-model evaluation details.

### Fixed

- `Sidereon.GNSS.QC.chi2_inv(0.0, dof)` and `chi2_isf(1.0, dof)` return `0.0`
  for positive degrees of freedom instead of refusing the boundary probability.

## [4.2.0] - 2026-11-26

### Added

- Closed-form Eckstein–Hechler and Brouwer–Lyddane propagation and
  mean/osculating element conversion.
- JPL DE binary ephemerides, daily IERS 2010 Earth orientation,
  analytic GCRS Sun and Moon positions, and TT/TDB conversions.
- ICGEM gravity fields with static and time-variable coefficients, uncertainty
  columns, tide-system conversion, and body-fixed potential and acceleration.
- ECOM1, ECOM2, empirical RTN accelerations, ordered force composition,
  estimable force parameters, variational propagation, and batch
  initial-state and force-parameter fits.
- SP3, broadcast, and sampled orbit scoring by prediction horizon, with
  radial, transverse, normal and SISRE statistics and coverage counts.
- Earth and lunar eclipse fractions, position gradients, GNSS block
  identification, published yaw laws, nominal yaw and Sun-fixed DYB axes.
- GNSS attitude along SP3, broadcast, sampled, analytic and continuous DP5(4)
  trajectories, with GCRF samples at TDB seconds past J2000 and optional JPL
  DE Sun positions. Earth-fixed sources support strict or permissive UT1
  validity with the built-in TDB provider.
- Ordered additional force objects for numerical state propagation with
  built-in gravity and fixed or table-driven drag.
- Full numerical propagation results with optional DP5(4) dense evaluation
  and coverage endpoints.
- Built-in TDB Earth orientation for contexts used by tides and other
  body-fixed forces, with explicit strict or permissive UT1 validity.

### Changed

- Engine update to `sidereon` 4.2.0 and `sidereon-core` 4.2.0.
- Numerical propagation integrates in elapsed TT and evaluates forces at
  absolute TDB epochs. Drag uses UT1 Earth orientation and UTC space weather.
- Solar radiation pressure defaults to apparent-disc occultation with WGS84
  oblate Earth and the Moon. Radiation and third-body forces use GCRS
  Sun and Moon positions. Solar flux uses the satellite–Sun distance.
- Spherical-harmonic gravity uses Holmes–Featherstone recursion, including
  on the polar axis.
- State-only orbit fits carry the first observation's TDB epoch on the fitted
  initial state and accept integer-nanosecond observation epochs.
- J2 gravity uses the Orekit J2 perturbation evaluation order.
- Omitted scoring, parameter-fit and radiation settings use core defaults.

### Fixed

- Covariance propagation honours the selected built-in forces, including
  `:twobody_j2`, and reports force selector refusals with their reasons.
- `propagate_state/3` and `propagate_to_with_context/3` require an explicit
  body-fixed frame provider for configured and additional tide forces.
- Numerical state, state-transition and covariance propagation with a context
  return `PropagationError` for rejected selectors and propagation failures,
  including `:invalid_dimensions` for a covariance with dimensions other than 6×6.
- Context-based decay estimates and orbit scoring return structured input
  refusals. Force-model decoding also reports invalid drag as `PropagationError`.
- Force evaluations retain core input and numerical refusals and recover
  finite results when intermediate arithmetic exceeds the floating-point range.
- Sun and Moon ephemerides and frame transforms retain structured refusal
  details. Both orbit parameter fits report rejected options and fit failures
  as `OrbitParameterFitError`.

## [4.1.0] - 2026-11-19

### Changed

- Engine update: `sidereon` 4.1.0 / `sidereon-core` 4.1.0.
- `Sidereon.Constellation.ground_tracks/3` and
  `Sidereon.Constellation.ground_tracks_detailed/3` now route through core's
  `ground_track_batch_serial` kernel in a single NIF call instead of looping
  per satellite.
- Look-angle, ground-track, visibility, and coverage-grid batches share each
  epoch's frame matrices across all satellites with bit-identical results
  (reducing 143 satellites × 51 epochs from ~250 ms to ~5 ms in core).

## [4.0.0] - 2026-11-16

### Added

- Add checked coverage visibility masks and access counts, and carried RTK filter updates.
- Add ADD v3.0 satellite models, RTKLIB single-clock DOP, a GDOP ceiling,
  joint innovation gates, and a multi-constellation combined sequential RTK driver.
- Add `QC.chi2_isf/2`, weighted Brown snapshot-RAIM protection levels,
  and explicitly named fault-free accuracy bounds.
- Report PPP posterior variance estimation and RTK arc mask and hold diagnostics.
- Preserve RAIM degree-of-freedom limits and unsupported ARAIM constellation
  identifiers in structured errors; forward GDOP ceilings across FDE, RINEX
  SPP and SBAS positioning entry points.
- Add `OMM.encode_kvn_lenient/1` and `OMM.encode_xml_lenient/1` for partial messages.
- Add CelesTrak GP and NAVCEN source metadata, URL builders, GP response
  parsing, and cache-first fetching. GP records retain native fields, source
  bytes, source positions, and typed rejections.
- Add TLE-to-OMM conversion, CCSDS header validation, OMM source spans, and
  fitted OMM header options.
- Add the precise-positioning `TEC`, `CycleSlip`, `Prep`, `RAIM`, and
  `Kinematic` modules, including lossless exact-epoch state, typed core errors,
  TEC arc leveling, dual-frequency preparation, snapshot FDE, and sequential
  kinematic PPP prediction and correction.
- Add reference/canonical PPP auto-init strategy entry points and the
  precise-positioning precomputed-state velocity least-squares API, including
  default configuration factories, direct range-rate prediction,
  detailed float/fixed PPP errors, and complete result and error maps.
- Add `Metadata.get_last/2`, `WritePolicy.as_read/1`, and the
  `InputErrorKind` `t()` type with `display/1`.

### Changed

- **Breaking:** PPP solution maps distinguish an estimated posterior variance
  factor from the a-priori unit scale; zero-redundancy FDE reports `:untested`.
- **Breaking:** RAIM and ARAIM errors preserve unsupported-domain and
  constellation details; observation rejection and GDOP validation have
  distinct error values.
- **Breaking:** RTK arc results include elevation-mask convergence, excluded
  satellites, reference satellites, and released holds with their reasons.
  Missing ambiguity columns and incomplete carried fixed-cycle states are refused.
- **Breaking:** Joint innovation-gate diagnostics have their own correction
  report field, with statistic, degrees of freedom, threshold, probability and verdict.
- **Breaking:** PPP protection levels now use Brown fault-mode protection and
  require positive redundancy. Use `fault_free_accuracy_bounds` for fault-free bounds.
- **Breaking:** Non-default options for the inactive filter kind, invalid gate
  probabilities, and simultaneous per-row and joint gates are refused.
- **Breaking:** OMM KVN and XML writers require the mandatory CCSDS fields.
  Malformed documents and missing alternative fields have distinct typed errors.
- **Breaking:** TLE epoch days must be finite and in the half-open range `[0, 1000)`.
- TDM values are plain structs, maps, atoms and strings and compare structurally with `==`.
- Elevation-weighted RTK solutions use RTKLIB receiver geodetic and satellite
  azimuth/elevation arithmetic.

### Fixed

- Tight EKF joint innovation gates reject outliers without changing the state
  or covariance and report diagnostics for accepted and rejected updates.
- Rejected loose updates preserve tight GNSS cross-covariance.
- Loose updates with every row removed by IGG III coast; per-row gate reports
  count the rejected rows, while joint gate reports are absent.
- Retry transient GP HTTP errors even when their bodies are empty or HTML.
  Repeat-download errors include the verified cached file path when available.

## [3.0.6] - 2026-10-30

### Fixed

- Reconcile SP3 accuracy bases after merging when retained uncertainty codes can
  be represented exactly. Unspecified bases in an earlier input no longer make
  a later input's known accuracy unwritable. Decoded uncertainties and unknown
  metadata are preserved; incompatible metadata still receives a strict refusal.
- Refuse exact-power accuracy conversions when their floating-point decoding
  changes the source standard deviation. An authorized change requires the
  explicit accuracy policy and appears in its report.

### Added

- Add `SP3.to_iodata_with_accuracy_rounding/3`,
  `SP3.to_sp3_string_with_accuracy_rounding/3` and atomic
  `Data.write_sp3_with_accuracy_rounding/4`. Their required `:conservative`
  policy rounds known standard deviations upward to the smallest finite
  representable value, with separate SI reports for record values and accuracy.
  Values beyond the finite output range remain errors.
- Exercise the accuracy regression fixtures in both package CI and the clean
  published Hex consumer, alongside the 3.0.5 record-rounding regressions.

## [3.0.5] - 2026-10-30

### Added

- Add opt-in SP3 column rounding writers that report maximum absolute SI changes; strict writers remain unchanged.
- Preserve strictly writable SP3 columns for grid-aligned merge and alignment products.

### Fixed

- Normalize extreme-scale quaternions robustly while preserving ordinary quaternion rounding.
- Reject zero probability values where probability inputs must be strictly between zero and one.
- Declare the exact public fields returned by RINEX observation-value and
  cycle-slip accessors rather than reducing each row to an untyped map.
- Declare every broadcast group-delay, CNAV parameter and evaluated CNAV
  correction struct field and its numeric contract in the public types.
- Reject explicitly empty RINEX RTK signal-pair lists while preserving the
  documented defaults when the option is omitted.

## [3.0.4] - 2026-10-18

### Fixed

- Reject RINEX 2 observation and cycle-slip epochs before observable types are
  declared, including empty `>` epoch records, while continuing to accept a
  declaration supplied by the file header or a preceding header event.
- Declare every GPS LNAV ephemeris struct field and its numeric contract in the
  public `Ephemeris.t()` type.
- Declare carried RTK arc ambiguity and information state as flat float lists,
  matching the values returned by the solver.

## [3.0.3] - 2026-10-12

### Fixed

- ARAIM preserves unbounded HPL and VPL as `:infinity`, instead of changing
  them to the largest finite float.
- Standalone inertial mechanization, simulation, and truth helpers preserve
  specific failures instead of reporting them as nominal-state errors.
- Correct Doppler range-rate documentation to state that positive values mean
  receding; the calculation is unchanged.
- Select transport compression from the exact dated product identity during GNSS fetches, so historical CODE `.Z` archives are decoded as Unix compress while current gzip products retain their behavior.
- Failed Lambert transfers return typed errors instead of successful zero velocity vectors.
- Decode GPS LNAV HOW fields correctly when the preceding word's D30* parity bit is set.
- Apply requested PPP seed meteorology and report invalid meteorology instead of silently using defaults.
- Emit an unterminated NTRIP sourcetable exactly once when the stream finishes at `ENDSOURCETABLE`.

## [3.0.2] - 2026-10-05

### Fixed

- Classical orbital-element results preserve undefined optional angles as
  `NaN` instead of replacing them with zero during Kepler propagation and
  equinoctial conversions.
- Relative-state helpers return native errors directly, and their bang
  variants raise those errors, instead of returning or raising nested error
  tuples.
- Sun and Moon batch helpers recognize native error tuples before decoding a
  successful position pair.
- Direct angle helper documentation and typespecs include the existing
  `{:error, :invalid_input}` result for degenerate or unsupported geometry.

## [3.0.1] - 2026-10-04

### Added

- Opt-in `:http_client_exception_diagnostics` callbacks report raised custom
  HTTP-client exceptions and call sites using redacted metadata. The terminal
  acquisition failure result stays unchanged; callback failures are ignored.

### Fixed

- The default NTRIP user-agent product now follows the core package version.

## [3.0.0] - 2026-10-04

### Added

- `Sidereon.GNSS.RTK.RinexArc.unresolved_carriers/1` and
  `Sidereon.GNSS.RTK.DualFrequencyRinexArc.unresolved_carriers/1` list, as
  `Sidereon.GNSS.RTK.RinexUnresolvedCarrier` structs, each satellite
  measurement the arc builder left out of an epoch because no configured phase
  observable had a carrier frequency, naming the receiver (`:base` or
  `:rover`), the epoch's index in that receiver's file, the satellite and the
  observable. `solve_static_rinex_rtk_baseline/5` and
  `solve_wide_lane_fixed_rinex_rtk_baseline/5` carry them as
  `:unresolved_carriers`.
- `Sidereon.GNSS.SBAS.unassigned_mask_corrections/2` counts, per PRN mask
  number, the corrections a GEO addressed to active mask bits that name no
  satellite.
- `Sidereon.Terrain.tile_horizontal_datum/1` returns the horizontal datum a DTED
  tile's DSI record states: `:wgs84`, `:wgs72`, `:unstated` or `{:other, text}`.
- `Sidereon.GNSS.Antex` keeps every record ANTEX 1.4 defines: `header` (version
  and system, the `PCV TYPE / REFANT` calibration type and reference antenna,
  header comments, and whether `END OF HEADER` is present), `blocks` (every
  antenna block in file order, each validity interval of one id included),
  `outer_comments` and `skipped_records`. Each antenna keeps its method records,
  comments before and after `TYPE / SERIAL NO`, whether it carries
  `# OF FREQUENCIES`, and each frequency section's `START OF FREQ RMS` section.
  `antenna_intervals/2`, `antenna_at/3`, `frequency/2` and `skipped_records/1`
  are new.
- `Sidereon.GNSS.RINEX.Clock` exposes the lossless clock model: `records/1`,
  `header_records/1`, the scale-tagged `series/1`, `skipped_records/1`,
  `diagnostics/1`, `notices/1`, `source_line/2`, the header facts
  (`version/1`, `layout/1`, `satellite_system/1`, `time_system/1`,
  `time_system_status/1`, `time_scale/1`, `record_count/1`), the edits
  `set_time_system/2`, `set_record_values/3`, `insert_record/3`,
  `remove_record/2`, `retain_records/2` and `edit_records/2`, which return a new
  product, `to_rinex_string_with_policy/2` with a `WritePolicy` and its
  departures, `from_series_rows/1`, `from_clock_points/2`,
  `clock_s_at_gps_seconds/3`, `civil_to_instant/2` and `civil_to_gps_seconds/1`.
- `Sidereon.Format.OMM.parse_xml_all/1` reads every OMM of an XML document or
  NDM combined instantiation and `parse_json_array/1` every record of a GP JSON
  array, each returning `{:ok, omms, skipped}` with each unreadable record as
  `{index, reason}`. `encode_json_discarding_comments/1` writes GP JSON without
  the comments GP JSON cannot carry.
- `Sidereon.Format.TLE.parse_with_warnings/3` returns the checksum warnings the
  policy accepted with the elements.
- `Sidereon.CCSDS.OPM.Covariance.to_matrix/1` and
  `Sidereon.CCSDS.OEM.Covariance.to_matrix/1` expand the 21 lower-triangle
  values to six symmetric rows without validation.
- `Sidereon.GNSS.Broadcast.skipped/1`, `departures/1` and
  `iono_corrections_at/2`, the ionosphere sets in effect at an epoch.
- `Sidereon.GNSS.Bias.notices/1` lists the departures and other findings of a
  read.
- `Sidereon.GNSS.RTCM.decode_message_with_policy/2`, `encode_with_policy/2` and
  `encode_frame_with_reserved/2`.
- `Sidereon.GNSS.SSR.from_rtcm_strict/4`.
- `Sidereon.GNSS.SBAS.decode_with_policy/3`, `parse_ems_log/2` and
  `parse_rtklib_log/2`, which take `:policy` and `:reference_week` and return
  every line's disposition as a `Sidereon.GNSS.SBAS.Log`.
- `Sidereon.GNSS.Positioning.solve/4`, `solve_with_doppler/5`,
  `solve_with_fallback/5`, `solve_batch/3`,
  `Sidereon.GNSS.StaticPositioning.solve/3` and `Sidereon.GNSS.QC.fde/4` take
  `:pseudorange_code`: `:single_frequency` (the default), from which the
  broadcast single-frequency group delay of the record the satellite clock came
  from is subtracted, as RTKLIB `prange` does, or `:ionosphere_free`, to which
  none applies.
- PPP observations accept `:signals`, `%{code1:, code2:, phase1:, phase2:}`,
  the tracking codes of the two pseudoranges and two carrier phases an
  ionosphere-free observation was formed from.
- SPP, static and static reference-station solutions report `ut1_degraded`
  (`nil`, `:before_coverage` or `:after_coverage`), and every fusion update map
  carries `:ut1_degraded`.
- `Sidereon.GNSS.Observables.predict/5` returns `sat_clock_relativity_s`, the
  relativistic term `-2 r·v / c²` a positioning model adds to a product clock
  (`:not_applicable` for a broadcast clock, `:unavailable` within 1 ms of the
  end of the product's coverage), and `single_frequency_group_delay_s`, the
  broadcast group delay a single-frequency model subtracts from the clock.
- `Sidereon.GNSS.Observables.pseudorange_transmit_geometry/6` returns the
  transmit-time geometry of a pseudorange as SPP, the static solve, DGNSS and
  PPP place it (RTKLIB `satposs` and `geodist`): the transmission epoch, the
  signal flight time, the satellite clock with its relativistic term and group
  delay, the unrotated satellite position, the range with the first-order
  Sagnac term, the line of sight, elevation and azimuth.
- `Sidereon.SpaceWeather.ap_history_at_with_policy/3` returns the NRLMSISE-00
  Ap history as a `Sidereon.SpaceWeather.ApHistory` with the least-trusted row
  class consulted, `ap_defaulted` and `bins_from_daily_ap`, the number of
  three-hour bins filled from a row's daily Ap.
- `Sidereon.SpaceWeather.diagnostics/1` returns the skipped lines and warnings
  of the parse that built a table, which were discarded.
- `Sidereon.SpaceWeather.Policy.lenient/0`, and the `:space_weather_policy`
  option of `Sidereon.Drag.estimate_decay/3` and `Sidereon.Propagator.propagate/3`,
  which reads a `:space_weather_table` under that policy.
- `Sidereon.GNSS.SP3.merge/2` reports what the merge did not write:
  `:dropped_input_epochs` (input epochs off an explicit `:epoch_interval_s`
  grid, or on no SP3 epoch record's tick), `:omitted_epochs` (union-grid epochs
  with no accepted cell), `:arc_withheld` (cells whose preferred source carried
  no position) and `:clock_omissions` (each source clock left out, with its
  reason and whether the cell has a clock from other sources). Epochs keep the
  representation the merge recorded.
- **Breaking.** `Sidereon.GNSS.SP3.check_continuity/2` and
  `continuity_verdict/4` refuse a negative `:residual_tolerance_m` with
  `{:error, {:bad_residual_tolerance_m, value}}`, and `merge/2` and
  `merge_input_identity/2` refuse one in `:verify_continuity` with
  `{:error, {:invalid_verify_continuity, {:bad_residual_tolerance_m, value}}}`;
  a residual tolerance is a distance.
- `Sidereon.GNSS.SP3.merge/2` takes `provenance: :summary | :full`, and its
  report carries `:provenance`, the per-epoch provenance the core recorded
  (`nil` when not requested): the selection behind each accepted cell under
  `:full`, every change of supplying source with its reason, and what each
  contributor covered. `Sidereon.GNSS.Data.fetch_merged_sp3/3` forwards the
  option.
- `Sidereon.GNSS.SP3.selected_nodes/4` and
  `merge_continuity_selected_nodes/4` return the position nodes the
  interpolations of a satellite in a window select, for a product and for the
  merged product a merge continuity report holds: the nodes window verdicts
  read.
- A merge continuity violation carries `:sources` and `:cells`, each with its
  epoch, its role in the finding and the selection the merge recorded for it.
  A continuity defect carries every field of its kind under the core's name
  beside the summary fields.
- `Sidereon.solid_earth_tide/8` takes `constants: :conventions | :iers_routine`,
  the Step 2 constants the core applies (`:conventions` by default);
  `:iers_routine` reproduces the IERS `DEHANTTIDEINEL` routine.

### Changed

- **Breaking.** `Sidereon.GNSS.SP3.to_sp3_string/2` now returns
  `{:ok, binary}` or `{:error, writer_error()}`; `to_iodata/2` returns
  `{:ok, iodata}` or the same typed refusal. Callers must unwrap success
  before passing the result to functions such as `:zlib.gzip/1`; a refusal
  retains its named tag and fields instead of being an opaque writer failure.
  See the [SP3 writer migration example](README.md#sp3-writer-return-values-in-30).

- **Breaking.** `Sidereon.GNSS.SP3.merge_continuity_verdict/3` takes the report
  and the window alone; it took the merged product as its second argument and
  ignored it. The report holds the merged product's interpolation nodes, and a
  violation influences a window when the nodes its interpolations select
  include the violation's held-out, repeated or pair-end record or straddle a
  handover between its records.
- **Breaking.** `Sidereon.GNSS.SP3.merge/2` takes any `:epoch_interval_s` that
  is a whole number of the 10-nanosecond ticks an SP3 interval states, as the
  core's merge does, and passes it to the core as given. It refused an interval
  that was not a whole number of seconds and rounded one within 1e-9 s of it,
  so a value such as `600.0000000005` merged on a 600 s grid; the core now
  refuses it, with its message as the error. `merge_input_identity/2` and
  persisted merge policies still bind whole seconds only, to within the core's
  1e-6 s, and bind the value as given, so the `stable_id` of such a value
  changes. `Sidereon.GNSS.Data.fetch_merged_sp3/3` refuses an
  `:epoch_interval_s` the identity cannot bind, and any option the facade
  refuses, before it fetches any product.
- **Breaking.** `Sidereon.GNSS.Data.merge_report_to_map/1` writes
  `schema_version: 3`, in the record layout the sidereon Python package writes
  and verifies, so a record either package writes verifies in the other. Each
  contributor carries `acquisition_facts` (not `acquisition`), and it and the
  `artifact_identity` carry `schema_version: 1`; the retrieval time is stated
  in UTC with a `+00:00` offset. The `merge_policy` carries `schema_version: 2`,
  the target interval as `target_epoch_interval_s`, `nil` systems for no
  filter, an empty `precedence_artifact_sha256` for a combining rule, and the
  `verify_continuity` (its residual tolerance null or at least 0) and
  `provenance` options. The `merge_report` carries the
  four omission lists `SP3.merge/2` reports, the merge continuity report (its
  attestation as `attested`, each violation's cells and sources, each defect's
  fields) and the provenance, the last two `nil` when the merge was not asked
  for them. `verify_merge_report/1` checks a version 3 record against itself,
  its agreement and its policy: one violation per defect whose cells are the records the defect
  rests on, in time order, with its sources, pair-end sources and
  contributor crossing following from them; the splices; nothing found by a
  check the policy did not request, and no more findings than checks; full
  provenance cells against the agreement cells, and the coverage and
  transitions the cells imply, with reasons the changes admit; clock
  omissions against the agreement's clock counts, never taking source 0 off
  its own datum, and a preferred source only under precedence; withheld arc
  cells only under satellite-arc precedence and never written; an input epoch
  off the target grid only with a target grid; omitted epochs holding no
  accepted cell; and every epoch on one known time scale and on the merge
  grid. It still verifies version 1 and 2 records in the layout this binding
  wrote them in; version 2 records carry the omission lists, which are checked
  by the same rules. Every version accepts an epoch the core holds for a UTC
  `23:59:60.x` label, on the next day's boundary with a negative fraction,
  which it refused, and a contributor recorded without an issue, which is the
  catalog's issue `"0000"` its identity states (every fetched final product),
  which it refused. A canonical or requested-sample contributor is checked
  against the identity and filename the catalog derives for it, and a
  canonical one must be a center without issues, a requested-sample one an
  ultra-rapid center. A version 3 record spells each acquisition failure one
  way, the vocabulary the Python package writes: `transport_failure`,
  `decompression_failure`, `product_validation_failure`,
  `cache_read_failure` and `cache_write_failure` where this binding's
  `SourceFailure` says `:transport`, `:decompression_failed`,
  `:product_validation_failed`, `:cache_read_failed` and `:cache_write_failed`,
  and every other case under the name it has; an `http_status` failure states
  its status, which in every version is 100-599. A failure no case describes
  is `unclassified_failure` with a `detail` holding the inspected reason (a
  new `Sidereon.GNSS.Distribution.SourceFailure` field), where it was
  `:unknown` or `:acquisition`; a response status outside 100-599 is a
  transport failure with the value in its message. Version 1 and 2 records
  may carry either package's earlier spellings, and no unclassified failure. `SP3.merge_input_identity/2` returns the two reporting options in
  its `:merge_policy`.
- **Breaking.** A `Sidereon.GNSS.Data.AbsentCenter` reason is one of
  `"no_candidate"`, `"catalog_unavailable"`, `"offline_cache_miss"`,
  `"product_not_published"`, `"checksum_mismatch"`, `"http_status"` and
  `"unclassified"`, the status in `:http_status` and, for an unclassified
  failure, the inspected reason in the new `:detail`; it was `"offline_miss"`, `"candidate_not_found"`,
  `"product_not_published:<status>"`, `"checksum"` or `"http_status:<status>"`.
  A version 3 record states each case with exactly the candidate fields it
  has; a version 1 or 2 record may also carry the earlier spellings, and no
  other reason.
- **Breaking.** `Sidereon.GNSS.SP3.position/4` returns the core's typed
  refusals, `{:error, {:insufficient_precise_nodes, sat_id, nodes, 11}}` and
  `{:error, :epoch_out_of_range}`, where it returned their message strings.

- **Breaking.** An ionosphere-corrected SPP or static solve no longer fails the
  epoch with `{:ionosphere_unsupported, sat}` when one satellite has no
  resolvable carrier. The satellite is left out and reported in `rejected_sats`
  as `:ionosphere_carrier_unresolved`, and the rest of the epoch is solved; an
  epoch left with too few satellites fails with `{:too_few_satellites, used,
  required}`. Reasons are tested in the order ephemeris, elevation mask,
  augmentation-grid coverage, carrier.
- **Breaking.** A RINEX RTK arc no longer fails with
  `{:missing_frequency, satellite, observable}`; see `unresolved_carriers/1`.
- **Breaking.** `Sidereon.GNSS.RTCM.encode/1`, `encode_frame/1` and
  `encode_message/1` refuse a message the wire format cannot state as
  `{:error, {:invalid_input, message}}` instead of writing it as another
  satellite or signal: an MSM satellite id outside `1..64`, a signal id outside
  `1..32`, a satellite or cell listed twice, a signal whose satellite is not
  listed, an ephemeris satellite field wider than the message's, and any
  satellite or signal number outside `0..255`. A body over the frame length
  limit, previously refused with the error text, is refused the same way.
- **Breaking.** `Sidereon.GNSS.Frequencies` resolves a GLONASS G1 or G2 carrier
  only for a channel in `-7..6`, returning `{:error, {:invalid_channel,
  channel}}` for any other, and resolves the GLONASS CDMA, SBAS and NavIC
  carriers the core added.
- Satellite identifiers take the shared `01`..`99` token range for every
  constellation: merge-report verification accepts them, and a GLONASS
  navigation record for an extended slot such as `R28` is read rather than
  skipped.
- **Breaking.** DTED terrain lookups return `{:error,
  {:unknown_terrain_elevation, fields}}` for a lookup weighting a null posting,
  `{:error, {:non_wgs84_terrain_tile, fields}}` for a tile on another horizontal
  datum, `{:error, {:missing_terrain_tile, fields}}` for a missing store tile
  and `{:error, {:parse, message}}` for a tile that does not read, including one
  whose origin disagrees with the tile its file name names, in place of
  `:invalid_input` or the error text. `Terrain.load_tile/1`
  and `Terrain.tile_elevation/3` return every DTED tile refusal by its own tag
  with its fields, including `{:null_posting, fields}` and the UHL metadata
  checks; `load_tile/1` previously returned a failed load inside `{:ok, _}`.
  Terrain-store errors gain `:tile_id_out_of_range`, `:tile_bounds_mismatch`
  and `:non_wgs84_tile`. SRTM voids converted to DTED are null postings rather
  than sea level.
- **Breaking.** `Sidereon.GNSS.Antex.Antenna` holds `frequencies` as a list of
  sections in file order, `dazi_deg` and `zenith_grid` as `nil` when the block
  has no such record, and its validity bounds as `Sidereon.GNSS.Antex.Epoch`
  with the exact fraction of a second, so `59.9999999` is kept to the seventh
  decimal. `zenith_start_deg`, `zenith_end_deg` and `zenith_step_deg` are
  replaced by `zenith_grid`. `satellite_antenna/3` searches every validity
  interval and takes a `NaiveDateTime` or an `Antex.Epoch`. Parse, write and
  lookup refusals are `{tag, fields}` pairs with every field the core carries;
  a label whose sections differ is `{:ambiguous_frequency, fields}`. The
  precise-positioning satellite antenna option reads every validity interval
  with its exact bounds.
- **Breaking.** `Sidereon.GNSS.RINEX.Clock` holds the core product behind a
  handle; the unedited product is written back byte for byte, header records
  and `AR`, `CR`, `DR` and `MS` records included. `clock_s/3` takes a civil
  epoch in the product's time scale, so a UTC or `GLO` product answers a
  `23:59:60` query on a leap-second day, and reads the query second with every
  digit. Errors are `{tag, fields}` pairs in place of text.
- **Breaking.** `Sidereon.GNSS.Time.epoch_to_split_jd/1`, `second_of_day/1` and
  `day_of_year/1` return `{:ok, value}` or `{:error, reason}`, and every epoch
  helper there names a field the core cannot take, as `{:invalid_epoch_field,
  field, value}` or `{:value_out_of_range, field, value}`, instead of raising.
  `second_of_day/1` reads only the clock fields.
- `Sidereon.GNSS.Ionosphere.klobuchar_delay/7`, `galileo_nequick_g_delay/7`,
  `nequick_g_stec/2` and `nequick_g_delay/3` name an argument that is not a
  number or that no double holds, and a `month` outside `0..255`, before the
  call. `from_node_samples/5` names an `exponent` outside the signed 32-bit
  range as `{:value_out_of_range, :exponent, value}`.
- **Breaking.** `Sidereon.Format.OMM` keeps every item of CCSDS 502.0-B-3
  tables 4-1 to 4-3: `classification`, `message_id`, `ref_frame_epoch`,
  `semi_major_axis_km`, `gm_km3_s2`, `spacecraft` (`OMM.Spacecraft`),
  `bterm_m2_kg`, `agom_m2_kg`, `covariance` (`OMM.Covariance`, the 21
  lower-triangle values as read), `user_defined` (`OMM.UserDefined`) and
  `comments` (`OMM.Comments`). `ccsds_omm_vers`, `mean_motion` and the
  TLE-related parameters are `nil` when the message does not state them; the
  struct no longer defaults them to `"2.0"`, `"U"`, 999 or 0, and a writer
  states a version only when the message holds one.
- **Breaking.** `Sidereon.Format.OMM.encode_kvn/1`, `encode_xml/1` and
  `encode_json/1` return `{:error, reason}` for a message their reader would
  not return unchanged: text with a line break or trimmed whitespace, a
  character XML 1.0 cannot carry, a non-finite number, an epoch the reader
  refuses, and, in GP JSON, any comment but the single header comment.
  `parse_json/1` refuses a document holding several records.
- **Breaking.** `Sidereon.Format.OMM.to_elements/1` returns the SGP4 element
  set the core forms from the OMM (`Omm::to_element_set`). It refuses a stated
  `MEAN_ELEMENT_THEORY` other than `SGP4`, `SGP/SGP4` or `SDP4`, a
  `CENTER_NAME` other than `EARTH`, a `REF_FRAME` other than `TEME` or a
  `TIME_SYSTEM` other than `UTC` with `{:incompatible_metadata, field, value}`,
  an OMM without `MEAN_MOTION` or `BSTAR` with `{:missing_field, field}`, and an
  epoch that names no UTC instant or an element that is not finite or out of
  range with `{:invalid_field, field, kind}`. An OMM without `NORAD_CAT_ID` gives
  elements whose `catalog_number` is `nil`, where the conversion refused it.
  `bstar` and `mean_motion_double_dot` are quantized to the TLE assumed-decimal
  fields as the core quantizes them, where they were copied unquantized, and
  the epoch keeps its femtoseconds and a UTC leap second in the new
  `Sidereon.Elements` field `epoch_jd`, which propagation uses, where they were
  dropped or refused. The decoded-map `parse/1` requires `"BSTAR"`, which SGP4
  propagates with, where an absent value was filled with zero, gives `nil` for
  an absent `"NORAD_CAT_ID"`, where it gave `""`, and leaves unstated
  mean-motion derivatives, `"CLASSIFICATION_TYPE"`, `"EPHEMERIS_TYPE"`,
  `"ELEMENT_SET_NO"` and `"REV_AT_EPOCH"` as `nil`.
- **Breaking.** `Sidereon.Elements` fields `classification`, `mean_motion_dot`,
  `mean_motion_double_dot`, `ephemeris_type`, `elset_number` and `rev_number`
  may be `nil`, and the struct gains `bstar_text` and
  `mean_motion_double_dot_text`, the TLE field text as read, which
  `Sidereon.Format.TLE.encode/1` writes back while it decodes to the stored
  value, so `00000+0` is no longer written as `00000-0`. A `nil` ephemeris
  type, element set number or revolution number is written as a blank field,
  where encoding refused it; SGP4 propagates a `nil` mean-motion derivative as
  it does a stated zero. `catalog_number` may be `nil`: SGP4 propagation,
  visibility and constellation passes carry it as `nil`, and
  `Sidereon.Format.TLE.encode/1` refuses such elements with `{:missing_field,
  :catalog_number}`, since a TLE states one. `epoch_jd` is the epoch as the
  core's split Julian date, `nil` for elements read from a TLE.
- **Breaking.** `Sidereon.Format.TLE.parse/3`, `parse_file/2`,
  `Sidereon.parse_tle/3` and `Sidereon.parse_tle_file/2` take `policy:
  :strict` (the default) or `:lenient`. Under `:strict` a column-69 digit that
  disagrees with the checksum, or a column 69 that is not a digit, is refused,
  where it was logged and accepted; `:lenient` reads it and reports it.
  Checksum warnings are `{line, kind, computed}` with `kind` `{:mismatch,
  digit}`, `{:not_digit, character}` or `:missing`.
- **Breaking.** `Sidereon.Format.TLE.parse_file/2` returns `rejected`, every
  non-blank line that did not become a satellite with its line number, name
  line and reason (`{:invalid, reason}`, `:missing_line_2`, `:orphan_line_2`,
  `:orphan_name`), and each satellite's `line_number` and `checksum_warnings`;
  `skipped` is the number of rejected entries, where it counted only records
  that failed SGP4 initialization and stray lines were dropped.
- **Breaking.** `Sidereon.CCSDS.OPM` and `Sidereon.CCSDS.OEM` keep the header
  `comments`, `classification` and `message_id`, the metadata `comments` and
  `ref_frame_epoch`, and the comments of every block (OPM state, Keplerian,
  spacecraft, covariance and maneuvers; OEM `data_comments` and
  `covariance_comments` as `OEM.Comment` at their positions); OPM gains
  `user_defined` and `user_defined_comments`. Covariances hold the 21
  lower-triangle values as read in `lower_triangle`, replacing `matrix`, so a
  matrix that falls short of positive semidefinite only through its printed
  digits is read. `OEM.skipped_states` is a list of `OEM.SkippedState` (line,
  segment, text, reason) instead of a count.
- **Breaking.** `Sidereon.CCSDS.OPM`, `Sidereon.CCSDS.OEM` and
  `Sidereon.CCSDS.CDM` `encode/2`, `encode_kvn/1` and `encode_xml/1` return
  `{:ok, text}` or `{:error, reason}`, refusing a message their reader would not
  return unchanged.
- **Breaking.** `Sidereon.CCSDS.CDM` keeps every item and comment of CCSDS
  508.0-B-1 tables 3-1 to 3-4: `ccsds_cdm_vers`, `comments`, `message_for`,
  `relative_comments`, `relative_position_rtn_m`, `relative_velocity_rtn_m_s`,
  the screening period, volume frame, shape, size (`screen_volume_m`) and entry
  and exit times, and per object `metadata_comments`, `od_parameters`
  (`CDM.OdParameters`), `additional_parameters` (`CDM.AdditionalParameters`),
  `state_comments`, `covariance_comments` and covariance rows 7 to 9
  (`drag_covariance_rtn`, `srp_covariance_rtn`, `thrust_covariance_rtn`). A
  covariance row group of the wrong length is refused by name, where it was
  padded with zeros or cut.
- **Breaking.** `Sidereon.GNSS.Constellation.from_celestrak_omm_lenient/2` and
  `from_celestrak_json_lenient/2` skip an entry without `NORAD_CAT_ID` with
  `norad_id: nil` instead of aborting; `Catalog` gains `unread`, the GP JSON
  array elements the OMM reader could not read, which were dropped.
  `from_celestrak_json/2` refuses such an element with
  `{:bad_celestrak_record, {:unreadable_record, index, reason}, nil}`.
- **Breaking.** `Sidereon.SGP4.fit_tle/2` elements carry `mean_motion_dot`,
  `mean_motion_double_dot` and `catalog_number` as `nil` when unstated, and a
  fitted OMM the KVN writer refuses is returned as
  `{:error, {:omm_kvn, reason}}` with the writer's typed reason.
- **Breaking.** OMM, OPM, OEM and CDM reader and writer refusals, TLE codec
  refusals and SGP4 element-set refusals are typed terms that carry every field
  the core refusal holds, documented in the new `Sidereon.CCSDS.Error`, where
  they were error text (OMM, CDM, TLE, SGP4) or a category atom with no fields
  (OPM, OEM). A refusal with no fields is its atom; one with fields is a tuple
  of its atom and its fields, such as `{:duplicate_field, field, first,
  second}`, `{:unwritable_text, field, value, issue}` with `issue` one of the
  text issues `:line_break`, `:surrounding_whitespace` and the others, and
  `{:in_record, index, reason}` for a record of a GP JSON array. A field the
  core names with a fixed identifier is a lowercased atom (`:mean_motion`),
  and text taken from the input is a string. The skipped records of
  `OMM.parse_xml_all/1`, `OMM.parse_json_array/1` and the constellation
  catalog's `unread` list carry typed reasons, and a rejected TLE file record
  is `{:invalid, reason}` with the SGP4 refusal. The writers refuse fields that
  cannot form a message as `{:invalid_length, group, expected, got}` (a
  covariance without 21 lower-triangle values, a CDM covariance row group of
  the wrong length) or `{:invalid_field, field, :out_of_range | :non_finite}`;
  OPM and OEM returned `:invalid_covariance` and CDM the error text.
- **Breaking.** `Sidereon.GNSS.Broadcast` keeps every record of the
  single-frequency messages whatever its health. A query selects among a
  satellite's records as RTKLIB `seleph` and `selgeph` do, and a selected
  record RTKLIB `satexclude` excludes yields no state. `records/1`,
  `record_count/1`, `glonass_records/1` and `glonass_record_count/1` include
  unhealthy records. One unreadable record no longer fails `parse/2`;
  `skipped/1` and `departures/1` report what was left out or read through.
- **Breaking.** `Sidereon.GNSS.Broadcast` states and
  `Sidereon.GNSS.Observables.predict/5` on a broadcast source return the
  satellite clock RTKLIB `satposs` returns, without the broadcast group delay
  (GPS and QZSS TGD, Galileo BGD, BeiDou TGD1, CNAV TGD less ISC).
  Single-frequency SPP, DGNSS and tight fusion subtract the delay, so a
  single-frequency broadcast SPP solution is unchanged, and ionosphere-free PPP
  on broadcast clocks no longer carries it.
- **Breaking.** `Sidereon.GNSS.Broadcast.DetailedRecord.issue_of_data` is `nil`
  for a GPS or QZSS CNAV-family record, which states none. `sv_accuracy_m` on
  `Record` and `DetailedRecord` is `nil` where the record states no accuracy.
  `DetailedRecord` gains `stated` (`Broadcast.StatedNavFields`), which
  `encode_rinex_nav/1` writes back. `nav_message` gains
  `:galileo_unclassified` and `:navic_lnav`.
- **Breaking.** `Sidereon.GNSS.Broadcast.encode_nav/1` returns `{:ok, text}` or
  `{:error, {:not_representable, line, reason}}`, and `encode_rinex_nav/1`
  refuses the same record sets: a CNAV-family record together with an
  unclassified Galileo record. `Sidereon.GNSS.QC.repair_nav_text/2` reports this
  as `{:repaired_product_unwritable, {:not_representable, line, reason}}`.
- **Breaking.** `Sidereon.GNSS.Broadcast.parse_rinex_nav_lenient/1` returns
  `departures` and `other` besides `records` and `skipped`, and each
  `SkippedNavBlock` has its `line`. `parse_rinex_glonass_lenient/1` keeps every
  readable record and returns `invalid` and `departures`; `SkippedGlonass` has
  its `line`.
- **Breaking.** `Sidereon.GNSS.Broadcast.iono_corrections/1` also returns
  `qzss`, `navic`, `galileo`, `galileo_disturbance_flags` and `beidou_bdgim`,
  and takes each set from the header or the latest RINEX 4 ionosphere frame.
- **Breaking.** `Sidereon.GNSS.Bias` readers are strict by default and take
  `policy: :lenient` to read a Bias-SINEX file that departs from Bias-SINEX
  1.00, or a CODE DCB title with an unknown time-system label.
- **Breaking.** `Sidereon.GNSS.Bias.Record` replaces `is_phase` with `family`
  (`:code`, `:phase`, `:mixed`) and `unit` (`:nanoseconds`, `:cycles`), and
  gains `line`. `Bias.info/1`'s `time_scale` is `nil` for a product without a
  usable time scale; `time_system_label` is new.
- **Breaking.** `Sidereon.GNSS.Bias.code_osb/5` and `code_dsb/6` return `{:ok,
  value_s, %{records: [index], overridden: [index]}}`, or a typed error naming
  why no value is given (`:absent`, `{:unsupported_scale, product, query}`,
  `{:ambiguous, records}` and others), where `{:error, :not_found}` stood for
  all of them.
- **Breaking.** `Sidereon.GNSS.RTCM.decode_messages/1` refuses a stream with any
  byte outside a CRC-valid frame or any frame that does not decode, as
  `{:error, text}`. `decode_stream/2` reads a noisy stream frame by frame; its
  diagnostics add `crc_failures` and `departures`, and a skipped frame's
  `reason` is an atom (`:truncated`, `:malformed`, `:departure`).
- **Breaking.** RTCM station coordinates, antenna descriptors, the six
  ephemerides and MSM messages carry `trailing_bits`, MSM messages carry
  `signal_mask`, and GLONASS ephemerides carry `negative_zero`.
  `decode_frame/1` returns `reserved`. `decode_stream/2` takes `policy:
  :lenient` to read such input, which the new `encode_with_policy/2` writes
  back byte for byte.
- **Breaking.** `Sidereon.GNSS.SSR.from_rtcm/4` reads every readable frame under
  the lenient RTCM policy and returns `{:ok, store, report}` with the stream
  diagnostics, the length of an unfinished trailing frame and each message the
  store refused. `from_rtcm!/4` uses `from_rtcm_strict/4`, which refuses
  anything it cannot read and apply in full. SSR orbit and clock corrections
  gain `transmitted_epoch_j2000_s` and `has_nav_message`.
- **Breaking.** `Sidereon.GNSS.SBAS.parse_ems/1` and `parse_rtklib/1` refuse a
  record whose message-type field differs from the type its message carries,
  and return `{:error, reason}` for any refused line. `LogBlock` gains
  `declared_message_type` and `pad_bits`.
- **Breaking.** `Sidereon.Ephemeris.state/4` always returns `velocity_km_s`; for
  a type 2 segment it is the derivative of the Chebyshev expansion, as CSPICE
  `SPKE02` forms it. Legs in different NAIF inertial frames are rotated rather
  than refused.
- **Breaking.** `Sidereon.GNSS.Observables.predict/5`, `predict_ranges/3` and
  the scenario simulator keep every bit of the flight time in the transmission
  epoch, where it was rounded to whole microseconds, which moved the range by up
  to 0.4 mm; `transmit_time` stays the reception epoch less the flight time
  rounded to whole microseconds. On a broadcast source the satellite velocity is
  the selected record's difference over 1 ms, as RTKLIB `ephpos` forms it, so
  range rates and Doppler predictions change.
- **Breaking.** SPP, the static solve, DGNSS and the tight GNSS/INS update place
  each satellite at its transmission epoch from the pseudorange, `t_tx = (t_rx -
  P / c) - dts`, as RTKLIB `satposs` does, where they solved the geometric light
  time from the receiver's time tag, which leaves out the receiver clock
  offset. `Sidereon.GNSS.Positioning.solve_with_doppler/5` reads each Doppler
  satellite at the transmission epoch of its pseudorange, the state the
  position solve used, and adds the rate of the first-order Sagnac term, as
  RTKLIB `estvel` forms its rows from the `satposs` states; a Doppler satellite
  without a pseudorange has no row. `Sidereon.GNSS.RTK.build_rinex_rtk_arc/4`,
  `build_dual_frequency_rinex_rtk_arc/4` and the RINEX baseline and
  reference-station solves built on them place each receiver's satellites from
  that receiver's own pseudoranges, and skip a satellite for an epoch where the
  source has no clock for it or its pseudorange is not a positive distance, as
  RTKLIB places none there. On an SP3 source the solves add to the satellite
  clock the relativistic term `-2 r·v / c²` RTKLIB `peph2pos` applies to a
  precise clock, and a satellite within 1 ms of the end of the product's
  coverage has no ephemeris. Solutions move by millimetres to decimetres, and on
  SP3 sources by metres to tens of metres.
- **Breaking.** PPP places each satellite at its transmission epoch from the
  observation's pseudorange in the same way. An observation whose code is zero
  or negative places no transmission epoch; it is left out of the solve and
  listed in the new `unplaced_observations` of
  `Sidereon.GNSS.PrecisePositioning.MultiEpochSolution` and `FixedSolution` as
  `%{epoch_index, satellite_id, ambiguity_id, reason: :code_not_positive}`.
- **Breaking.** A PPP float or fixed solve leaves out every epoch left without
  observations and solves the rest. `epoch_clocks` of `MultiEpochSolution` and
  `FixedSolution` holds one clock per solved epoch, each with its
  `epoch_index`, and the new `solved_epoch_indices` lists the solved input
  epochs.
- **Breaking.** `MultiEpochSolution` gains `ssr_bias_exclusions`,
  `residual_screen_removals`, `metadata.residual_screen` and
  `metadata.solve_options`; `FixedSolution` gains `ssr_bias_exclusions`.
  Residual rows gain `epoch_index` and `ambiguity_id`. `solve_ppp_fixed/4`
  passes all of them back to the fixed solve, and refuses a residual row
  without `ambiguity_id` with `{:invalid_float_solution,
  :residual_ambiguity_id}`. Each SSR bias exclusion carries every field of the
  core record: the observation, which bias was missing, why the recorded biases
  do not hold at the transmission time, and the bias lookup's report row with
  each signal's query result; a phase continuity token and a source error,
  which the core does not let a caller build, carry a handle holding the core
  value. The fixed solve takes the records back unchanged and starts from
  them.
- **Breaking.** A PPP solve fails with
  `{:insufficient_observations_after_ssr_bias_exclusion, excluded, retained,
  required}` when leaving out observations without a required SSR/HAS bias
  leaves too few.
- **Breaking.** Every entry point that reads UT1 through an ephemeris source or
  a frame transform returns a UT1 outside the UT1 table as
  `{:ut1_outside_coverage, :before_coverage | :after_coverage}`, where it
  dropped the satellite or reported another error: SPP, DGNSS, static, FDE,
  PPP, tight fusion updates, RTK RINEX arcs, static reference-station modes,
  ARAIM, SBAS protection levels, scenarios (`{:ut1_outside_coverage,
  satellite, side}`), `Sidereon.OrbitDetermination` fits, which also return
  `:ut1_validity_mismatch` when a provider's UT1 policy differs from the fit's,
  and `Sidereon.GNSS.ReducedOrbit` fits. `Sidereon.GNSS.DGNSS.corrections/5`
  returns the refusal instead of raising.
- **Breaking.** `Sidereon.SpaceWeather.Policy` defaults to the core default
  policy: `require_geomagnetic: true`, so a blank daily Ap or three-hour Ap bin
  is refused with `{:missing_data, ...}` instead of filled, and the new
  `allow_not_observed: false`, so a row whose F10.7 flux qualifier is 3 (no
  observation) is refused with `{:rejected_by_policy, :not_observed, ...}`.
  Such rows read as the new class `:not_observed`; flux qualifiers 2 and 4 read
  as `:interpolated`, where 2 and 3 read as `:observed`. `sample_at/2`,
  `space_weather_at/2`, `ap_array_at/2`, decay estimation and propagation with
  drag on a table refuse Ap values the file does not state, where they substituted the quiet Ap of 4
  or the daily Ap without a report.
- **Breaking.** SPP and the static solve re-select, re-mask and re-weight the
  satellites at every iterate, as RTKLIB `estpos` does, and a converged solve
  reports `metadata.status` `:selection_settled`. `metadata.status` also takes
  `:outer_budget_exhausted` for a robust-reweighted solve that ran out of outer
  iterations, with `converged: false`; `converged` describes how the whole
  solve ended. `Sidereon.GNSS.Positioning` solves return
  `{:error, {:selection_unsettled, passes}}` and
  `Sidereon.GNSS.StaticPositioning.solve/3` returns
  `{:error, {:selection_unsettled, passes}}` when the selection does not
  settle; `Sidereon.GNSS.QC.fde/4` reports it the same way. SPP, static,
  DGNSS, fusion and RTK solutions seeded by SPP move with it.
- **Breaking.** `Sidereon.Elements` gains `omm_epoch_days`, the day count since
  1949-12-31 an OMM's epoch states. `Sidereon.Format.OMM.to_elements/1` sets it
  for an epoch of whole microseconds, and SGP4 then initialises the elements
  as python-sgp4 2.22's `sgp4.omm.initialize` does, with `bstar` and
  `mean_motion_double_dot` as the OMM states them; the OMM epoch takes
  python-sgp4's split Julian date. An OMM with any other epoch is bridged as a
  TLE, with `bstar` and `mean_motion_double_dot` quantized at the TLE writer's
  rounding, below 1e-10 at exponent -9; a value no TLE field holds passes
  through unquantized, and `Sidereon.Format.TLE.encode/1` refuses it.
- **Breaking.** `Sidereon.Format.TLE.encode/1` spells B\* and the second
  mean-motion derivative as python-sgp4's `export_tle` does: a zero B\* is
  `" 00000+0"`, a zero second derivative `" 00000-0"`, and ties round to even
  on the value's own digits.
- **Breaking.** Pass prediction and look angles propagate SGP4 at the split
  Julian date Skyfield 1.54 uses for the same UTC instant, so pass maximum
  elevations and topocentric states move in their last bits.
- UTC conversions from 1997-01-01 to 1997-06-30 and from 1998-01-01 to
  1998-12-31 were one second off: the embedded leap-second table dated the
  1997 and 1999 leap seconds to 1997-01-01 and 1998-01-01, where IERS dates
  them 1997-07-01 and 1999-01-01.
- `Sidereon.GNSS.RINEX.Clock` GPS seconds are the correctly rounded value of
  the civil tag, where the sum of the split Julian date's parts missed it for
  about one microsecond epoch in seven.
- PPP auto-initialisation passes each GLONASS observation's FDMA channel to its
  SPP seed.

### Fixed

- `klobuchar_delay/7` and `galileo_nequick_g_delay/7` returned a value the
  model refused as `{:ok, {:error, :invalid_input}}`; they return
  `{:error, :invalid_input}`.

- A function that returns `{:ok, _}` or `{:error, _}` around a native call no
  longer raises `KeyError` when the call cannot decode an argument: a value of
  another type, a map without a key the call reads, an integer outside the
  range the call accepts, or a handle to another kind of resource. It returns
  `{:error, {:invalid_argument, native_call}}`, and an argument that must be a
  number and is not one returns `{:error, {:arithmetic_error, native_call}}`;
  both are `t:Sidereon.argument_error/0`. A failure a decoder reports by field
  name is returned as before. Any other exception raised from Erlang inside
  these functions is raised as itself, where it too became `KeyError`.
- The accessors that raise `ArgumentError` when the native call fails, such as
  `Sidereon.GNSS.SP3.satellite_ids/1`, `Sidereon.GNSS.Broadcast.records/1` and
  `Sidereon.GNSS.RINEX.Observations.header/1`, raise it for these arguments too,
  in place of `KeyError`.
- `Sidereon.GNSS.Bias` loaders and `Sidereon.GNSS.ARAIM.araim/3` returned the
  `ArgumentError` struct itself as the reason for such an argument; they return
  `{:invalid_argument, native_call}`.
- `Sidereon.GNSS.Ntrip.sourcetable/2` with `:transport_fun` lets an exception
  the transport raises reach the caller as itself, as the stream already did.
  An Erlang error the transport raised was returned as `{:error, term}`, and an
  `ArgumentError` became `KeyError`.

## [2.1.1] - 2026-09-22

### Fixed

- CODE predicted ionosphere maps resolve to the archive AIUB now serves them
  from. `:cod_prd1` is `CODE/IONO/PRD/COD0OPSP0D_<date>0000_01D_01H_GIM.INX.gz`
  and `:cod_prd2` is `CODE/IONO/PRD/COD0OPSP1D_<date>0000_01D_01H_GIM.INX.gz`;
  the `CODE/IONO/P1/<year>` and `CODE/IONO/P2/<year>` `COD0OPSPRD` trees they
  were read from stopped receiving issues after 2026-09-21 and are now empty,
  so every predicted-IONEX request returned not-published. For the dates both
  layouts carried the objects decompress to the same bytes. The two lines now
  carry distinct official filenames, so their identities and cache paths
  differ by name as well as by prediction horizon. Publication status counts
  only objects under `CODE/IONO/PRD/`, not the rolling copies CODE keeps at
  the tree root.

### Changed

- Engine update: sidereon 2.1.1 / sidereon-core 2.1.1, which carries the
  predicted-map layout fix above.

## [2.1.0] - 2026-09-05

### Added

- Expose SP3 interpolation policy (`gap_threshold_factor`) across SP3 parsing, continuity checking, merge verification, precise ephemeris sample sources, and precise interpolant artifacts:
  - `Sidereon.GNSS.SP3.load/2`, `SP3.load!/2`, `SP3.parse/2`, and `SP3.parse_exact/3` accept `:gap_threshold_factor` (default `1.5`, must be > 1.0).
  - `Sidereon.GNSS.SP3.gap_threshold_factor/1` returns the configured gap threshold factor for an SP3 product.
  - `Sidereon.GNSS.SP3.check_continuity/2`, `SP3.continuity_verdict/4`, and `SP3.merge/2` (via `:verify_continuity`) accept `:gap_threshold_factor`.
  - `Sidereon.GNSS.PreciseEphemeris.from_samples/2` and `PreciseEphemeris.gap_threshold_factor/1`.
  - `Sidereon.GNSS.PreciseEphemeris.Interpolant.from_sp3/2`, `from_samples/2`, `from_precise_ephemeris_samples/2`, `artifact_bytes/2`, and `gap_threshold_factor/1`.
  - `Sidereon.GNSS.PreciseEphemeris.InterpolantArtifact` and `PreciseInterpolantArtifact` support `:gap_threshold_factor` in `artifact_bytes/2` and expose `gap_threshold_factor/1`.

### Changed


- Engine update: sidereon 2.1.0 / sidereon-core 2.1.0. Additive upstream release: the SP3 coverage-gap threshold is now a validated, product-carried policy (`Sp3InterpolationOptions`, default 1.5 and bit-identical to before), the SP3 window-scoped continuity reach is derived from the interpolator's actual selectable node spans, and RINEX 4 CNAV week/TOW round trips are stable at the week boundary.

## [2.0.0] - 2026-09-02

### Changed

- Engine update: sidereon 2.0.0 and sidereon-core 2.0.0 from crates.io registry.
- Struct instantiation modernization: all public non-exhaustive option and config structs now use canonical constructors (`Default::default()` or `::new(...)`) followed by explicit field assignments, preserving field coverage and strict backwards compatibility.
- Zero behavioral change: full precision, exact test value pinning, and complete parity preserved across all modules.

## [1.4.1] - 2026-08-31

### Changed

- Engine update: sidereon 1.4.1 / sidereon-core 1.4.1 with
  trust-region-least-squares 0.11.0. Portable scalar numerics keep coordinate
  transforms bit-identical across x86_64 and arm64 and align converged GNSS fit
  diagnostics across architectures.

## [1.3.3] - 2026-08-30

### Fixed

- `parse_archive_listing/1` runs on a dirty CPU scheduler and borrows its body
  as text instead of copying it, so a large listing no longer blocks a normal
  BEAM scheduler or duplicates the body in memory. A body that is not UTF-8
  now returns `{:error, {:unrecognized_archive_listing, reason}}` rather than
  raising. Covered by a scheduler-safety test on a single-scheduler peer.

### Changed

- Engine update: sidereon 1.3.3 / sidereon-core 1.3.3. Archive-listing parsing
  is no longer quadratic (154 s to 0.23 s on AIUB's ~426k-row listing), and
  transcendental math is bit-identical across x86_64 and arm64.

## [1.3.1] - 2026-08-29

### Changed

- Engine update: sidereon 1.3.1 / sidereon-core 1.3.1. This release keeps the
  shared release number across the language interfaces, which ships the Go
  interface relicense from Apache-2.0 to MIT. No interface API changes.

## [1.3.0] - 2026-08-29

### Changed

- Engine update: sidereon 1.3.0 / sidereon-core 1.3.0. This release keeps the
  shared release number across the language interfaces, which now include a Go
  interface. No interface API changes.

## [1.2.0] - 2026-08-28

### Added

- Raw, lenient, and GLONASS NAV record lists with arbitrary-list encoding;
  RINEX observation-code and version-aware frequency and wavelength lookups;
  single- and dual-frequency RINEX RTK arc builders with intermediate handles;
  and explicit DTED tile-list byte and file builders.

### Fixed

- The native pins now track the engine release. They were left at
  `=1.1.0` when the package moved to 1.1.1, so that release built against the
  previous engine version.

### Changed

- Engine update: sidereon 1.2.0 / sidereon-core 1.2.0, which corrects lenient
  RINEX 4 CNAV decoding and RTKLIB SBAS wire-form preservation.

### Added

- `Sidereon.GNSS.Broadcast` now exposes raw RINEX NAV record-list parsing,
  lenient skipped-block diagnostics, arbitrary-list encoding, and unfiltered
  GLONASS record parsing through the pinned core parser.
- `Sidereon.GNSS.Frequencies` now exposes version-aware full observation-code
  frequency and wavelength mappings, including BeiDou version policy and
  GLONASS FDMA channels.
- Public single- and dual-frequency RINEX RTK arc builders with retained
  intermediate handles and explicit DTED tile-list store builders.

## [1.1.1] - 2026-08-26

### Fixed

- Req 0.7 no longer warns when Sidereon selects its supervised Finch pools;
  all three HTTP paths now use Req's current named-pool option. No API changes.
- The install snippets in the README, the NIF README, and the Livebooks still
  pinned `~> 0.35`, `~> 0.38`, and `~> 0.9`; they now pin `~> 1.1`, and the
  suite fails if they lag `mix.exs` again. No API changes.

## [1.1.0] - 2026-08-24

### Added

- Source localization accepts `include_influence: false` to skip per-sensor
  leave-one-out re-solves, and exposes the Schau–Robinson
  `closed_form_initial_guess/4` initializer. `chan_ho_initial_guess/4` remains
  as a deprecated alias.

### Changed

- Source sensor influence scores are now
  `max(abs(residual_s), abs(leave_one_out_residual_s)) / timing_sigma_s`;
  robust-loss downweighting is reported separately in `loss_weight`.

## [1.0.1] - 2026-08-22

### Changed

- engine update: sidereon-core 1.0.1 with trust-region-least-squares 0.10.0 (unified fail-closed HostNumerics backend seam; host power dispatch reproduces NumPy's stride-0 scalar-exponent fast paths bit-for-bit). No interface API changes.

## [1.0.0] - 2026-08-21

Sidereon 1.0.0 across every interface. The engine's stability commitment
applies here too: additions arrive without breaking existing callers.

### Added

- Exact-cache single-flight coalescing: `Sidereon.GNSS.ExactCache` gains
  `:single_flight` options and `{:hit, entry} | {:owner, owner}` outcomes
  with typed timeout and ownership-loss errors; concurrent requesters for
  one product identity coalesce onto a single download.
- Window-scoped continuity verdicts: `SP3.stencil_extent/1`,
  `SP3.continuity_verdict/4`, and the merge-report equivalent answer
  whether any recorded defect influences a bounded evaluation window,
  with the stencil reach derived from the interpolator itself.
- `Data.next_issue_due/3`: network-free next nominal issue for cataloged
  product lines, naming the ultra lines' observed and predicted halves.

### Changed

- Engine pinned to `sidereon-core` 1.0.0.

## [0.39.1] - 2026-08-11

### Fixed

- DTED terrain lookups compute the grid cell and intra-cell fraction in
  exact integer arithmetic (engine fix): the binary64 scaling product
  rounded away up to 4096 ULP of the fraction and could flip a
  coordinate strictly below a posting into the next cell's stencil.
  No API change; heights at dyadic-exact coordinates are byte-identical.

### Changed

- Engine pinned to `sidereon-core` 0.39.1.

## [0.39.0] - 2026-08-10

### Added

- Attested opens for both mapped artifact readers:
  `Sidereon.Terrain.MmapTerrain.from_path_attested/2` and the
  precise-interpolant equivalent, recording a caller-attested content
  checksum instead of hashing the payload at open. `digest_provenance/1`
  returns `:verified` or `:attested`, and `verify/1` escalates to the
  full hash pass on demand. Malformed claims are typed errors, never a
  silent fallback to hashing.

### Changed

- Engine pinned to `sidereon-core` 0.39.0.

## [0.38.0] - 2026-08-09

### Changed

- Terrain stores and precise-interpolant artifacts opened from a path are
  now memory-mapped rather than read into memory. `terrain_store_mmap_from_path`
  previously read the whole file, so a 30+ GB store cost its size in
  process memory before the first lookup; it now maps the file read-only
  and the reader owns the mapping. No API change - existing callers get
  this by upgrading.

  The mapping is demand-paged, so a reader querying a geographically local
  region faults in only the pages covering those tiles. Construction parses
  the header, datum tag, and tile index and nothing else.

- Engine pinned to `sidereon-core` 0.38.0 with its `mmap` feature enabled.

## [0.37.0] - 2026-08-09

### Added

- `Sidereon.GNSS.SP3.check_continuity/2` attests that a parsed or merged
  product is physically continuous, or reports each violation with its
  epochs and magnitude. Two checks with different jobs: a physical
  earth-fixed speed gate that cannot false-positive and catches gross
  corruption, and a hold-out interpolation residual that supplies the
  sensitivity a speed gate structurally cannot (adjacent GNSS MEO epochs
  are hundreds of kilometres apart, so a metre-scale splice is invisible
  to any physical bound). Reports rather than refuses.

### Changed

- Engine pinned to `sidereon-core` 0.37.0.

## [0.36.5] - 2026-08-08

### Added

- A `:portable` variant of the glibc Linux precompiled NIFs
  (`x86_64-unknown-linux-gnu--portable`, `aarch64-unknown-linux-gnu--portable`),
  zig-linked against a glibc 2.17 floor so the artifact is self-contained on
  old-glibc hosts and in zig-based packaging pipelines such as Burrito. Opt
  in at compile time with `SIDEREON_PORTABLE_NIF=1` or
  `config :sidereon, portable_nif: true`; without the opt-in, artifact
  selection is unchanged. The musl artifacts are already self-contained and
  have no variant. CI verifies the variant's glibc symbol ceiling and
  load-smokes it alongside the musl artifacts.

## [0.36.4] - 2026-08-07

### Added

- Precompiled NIFs for `x86_64-unknown-linux-musl` and
  `aarch64-unknown-linux-musl`, so musl-based deployments (Alpine container
  images, including the standard `hexpm/elixir:*-alpine-*` bases) install
  without a Rust toolchain. The musl NIFs link the C runtime dynamically
  (`-crt-static`), as a static-crt object cannot be loaded as a NIF.

### Changed

- The FTP transport's default client is now `Sidereon.GNSS.FtpClient`, a
  minimal passive-mode anonymous-FTP client over `:gen_tcp` (RETR/LIST,
  TYPE I, RFC 959 multiline replies, FTP 550 as `:epath`), removing this
  library's dependency on OTP's `:ftp` application ahead of its OTP 30
  removal. Live-verified against the WHU archive for listings, exact
  acquisition, and merge. The `:ftp_module` application-env seam remains
  for callers preferring OTP's client (OTP <= 29) or their own.

## [0.36.3] - 2026-08-04

### Fixed

- Exact acquisition (`Distribution.acquire/2` and everything built on it,
  including `fetch_merged_sp3/3`) now acquires cataloged `ftp://` products.
  0.36.1's FTP transport lived only in the `Data` layer, so a WHU `wum_nrt`
  candidate - whose identity 0.36.2 fixed - was still rejected as
  `{:malformed_url, ...}` by the exact path's URL validation, and because
  that is an error rather than an absence, wiring the center into a merge
  set halted the whole batch. The `ftp` scheme is now accepted for hosts the
  core catalog itself serves over FTP (everything else stays http/https,
  redirect policy untouched), downloads route through the same bounded
  `:ftp` transport with its `:ftp_client` injection, and FTP 550 maps to
  the same typed `:product_not_published` absence as an HTTP 404 - a
  missing hourly issue degrades a merge batch instead of killing it.
  Verified live end to end: `fetch_merged_sp3` acquiring and merging
  `gfz_ult` (HTTPS) with `wum_nrt` (FTP), the candidate walk degrading
  through genuinely absent hourly issues on the way. Found by downstream
  0.36.2 verification; regression tests now sit at exactly this seam.

### Notes

- Merging `wum_nrt` with the IGS/ESA/GFZ operational ultras is the
  catalog's first mixed frame-label pair (`IGS20` vs `IGc20`). The merge's
  frame reconciliation fails closed on mismatched labels by design; assert
  the equivalence explicitly via
  `asserted_frame_label_sets: [["IGS20", "IGc20"]]` when your policy
  accepts it.

## [0.36.2] - 2026-08-04

### Fixed

- `Distribution.identity/1` no longer parses a filename-bearing product's
  identity through an interface-side filename grammar. That duplicated
  parser missed the `NRT` solution token the core learned in 0.36.0, so
  every cataloged WHU `wum_nrt` ultra candidate - which always carries a
  filename - died at identity parsing before any download, even with FTP
  transport working. Identity fields now always come from the one core
  catalog; a declared filename is verified against the core-derived
  official filename and a mismatch fails closed. The duplicated grammar and
  its token table are deleted, so the next core token addition cannot
  diverge here again. Found by downstream 0.36.1 verification.
- Engine crates updated to 0.36.3, whose `parse_archive_listing` accepts
  AIUB whole-tree CSV rows with spaces in unrelated object paths; 0.36.1's
  `publication_status/3` for CODE lines followed the redirect and then
  rejected the entire live 426k-row listing over one such row.

## [0.36.1] - 2026-08-04

### Fixed

- `Data.publication_status/3`'s built-in listing fetch now goes through the
  acquisition transport's bounded, host-allowlisted redirect policy. AIUB's
  whole-tree listing URL - the single bounded URL for every CODE product
  line - 302-redirects to its object store, so 0.36.0 reported
  `{:unreachable, url, {:http_status, 302}}` for all CODE publication-status
  queries, including the predicted-GIM lines the publication-lag work was
  motivated by. A 3xx is neither an authoritative 404 (walk-back semantics
  are unchanged) nor a transport failure.

### Added

- Anonymous-FTP transport (OTP `:ftp`, no new dependency) for cataloged
  `ftp://` archives, bounded exactly like the HTTP path: connect timeout,
  streamed chunk cap, `:ftp_client` injection for network-free tests, and
  FTP 550 mapped to archive absence like an HTTP 404. This makes the Wuhan
  `wum_nrt` hourly line - the only additional 02D/05M ultra source, i.e. the
  only new grid-defining alternative - acquirable from Elixir, including
  `publication_status/3` over its FTP directory listings.

### Notes

- Elixir 0.36.0 already accepts the `WUM` publisher and `near_real_time`
  solution-class tokens in caller-supplied identities (the fix the Python
  and WASM 0.36.1 releases shipped separately landed here before the Hex
  publish); a regression test now pins that. Engine crates stay at their
  0.36 series; this release pins 0.36.1 for lockstep with the other
  interfaces.

## [0.36.0] - 2026-08-04

### Added

- Publication-lag resilience surface over core 0.36.0:
  `Data.predicted_ionex_line_candidates/2` (the opt-in CODE `P1`/`P2`
  cross-line walk for one map date - never a neighboring day's map, each
  candidate keeping its own line identity), `Data.parse_archive_listing/1`
  (closed dialect detection: an unrecognizable listing body is
  `{:error, {:unrecognized_archive_listing, reason}}`, never a best-effort
  empty result), `Data.newest_published_product/3`,
  `Data.publication_listing_urls/3`, `Data.published_issue_age_minutes/2`,
  and `Data.resolve_first_published/2`.
- `Data.publication_status/3`: one bounded networked query reporting the
  newest published issue for a center and product line and its lag behind
  nominal, without fetching product bytes. An authoritative 404 walks back
  one directory; a transport failure or unreadable listing is
  `{:unreachable, url, reason}` and never walks back - "nothing published"
  and "archive did not answer" are distinct outcomes. `observed_at` is the
  archive-reported modification text, verbatim.
- `Data.fetch_ionex/3` accepts `cross_line: true` (CODE predicted centers)
  to walk the sibling predicted line for the same map date before falling
  back a day, cache-first, with provenance naming the line actually served.
  Off by default: the single-line request stays fail-closed.
- The Wuhan MGEX near-real-time orbit line (`:wum_nrt`, hourly `WUM0MGXNRT`
  02D/05M over anonymous FTP, archive-verified from 2024-07-03) flows
  through the catalog surface, with the `near_real_time` solution class.

### Changed

- Updated `sidereon` and `sidereon-core` to 0.36.0.

## [0.35.0] - 2026-07-24

### Fixed

- Observation QC now treats a RINEX `INTERVAL` of zero as the
  standards-defined unavailable value, reports `OBS-H19` at informational
  severity, and infers cadence from body epochs when possible. Negative parsed
  values, and non-finite values in programmatically constructed core headers,
  report `OBS-H20` as invalid metadata. Neither kind is used for calculations;
  an unresolved cadence remains explicit when the body cannot supply one.
  Explicit caller interval overrides must still be finite and positive.
- Opt-in interval repair replaces unavailable or invalid source metadata when
  cadence can be inferred and removes it when cadence is unresolved. Default
  repair preserves source `INTERVAL` metadata.

### Changed

- RINEX repair option defaults now match the canonical Rust interface and the
  Python, C, and WASM bindings: interval, last-epoch, observation-count,
  empty-record, and unsupported-record repairs are opt-in; record sorting
  remains enabled by default.
- Updated the native backend to `sidereon` and `sidereon-core` 0.35.0.

### Compatibility

- Observation QC call signatures are unchanged, and positioning, orbit, and
  other solver numerical kernels are unaffected. Elixir callers that relied on
  the former eager repair defaults must now pass the corresponding repair
  options explicitly.

## [0.34.0] - 2026-07-21

### Added

- `Sidereon.GNSS.Data.sp3_content_start_convention/3` exposes the core's exact
  relationship between an SP3 filename epoch and first content epoch, including
  the official historical GFZ ultra-rapid transition.
- `Sidereon.GNSS.Data.supported_samples/4` exposes the core's product-, date-,
  and issue-aware set of officially cataloged sampling tokens. Product
  constructors enforce the same set before deriving filenames, URLs,
  identities, or cache keys.

### Fixed

- Exact SP3 parsing and acquisition now accept the public terminal-record
  variants supported by the core: bare `EOF` or `EOF` followed only by ASCII
  spaces through column 80, with LF, CRLF, or no final separator. Malformed or
  missing terminal records and nonblank trailing content remain terminal
  integrity failures.
- Bounded gzip acquisition now follows RFC 1952's member-sequence model under
  one cumulative output limit. Every member must have a complete header,
  DEFLATE stream, CRC32, and ISIZE trailer; corrupt or truncated later members
  and non-member trailing data fail before exact-product parsing, distributor
  fallback, or cache publication. Valid concatenated members and large legal
  optional headers are accepted.
- Built-in HTTP and local-file acquisition now stop at the compressed-input
  cap instead of buffering an oversized archive first. Error precedence for
  redirects and ordinary publication absence is unchanged.
- Identity-derived exact SP3 validation now applies cataloged filename/content
  start semantics. Direct `Sidereon.GNSS.SP3.ExactRequest.new/4` requests
  retain supplied-date semantics.
- Ultra-rapid exact candidates now contain only dated span/cadence variants
  evidenced for the exact center, date, and issue. CODE's moving latest-product
  snapshot is excluded because it is not the dated one-day product; the
  documented GFZ `2021-05-15 0000` cadence overlap remains the only
  two-candidate issue. Caller-built identities must use the cataloged span.

### Changed

- Updated the native backend to `sidereon` and `sidereon-core` 0.34.0.

### Compatibility

- The new catalog query is additive; existing Elixir call signatures and all
  numerical behavior are unchanged. Ultra-SP3 candidate lists can be shorter
  because unsupported alternate spans/cadences and CODE's non-exact moving
  snapshot are no longer returned. Reports or cache entries that claimed that
  snapshot as a dated identity no longer verify. This is a minor release
  because the catalog API is public and historical GFZ and canonical-span
  validation are newly enforced.

## [0.33.1] - 2026-07-20

### Changed

- Multi-distributor fallback now continues after ordinary publication absence,
  retired endpoints, and exhausted source-local transport availability while
  keeping integrity and configuration failures terminal. Retryable HTTP status
  is limited to 408, 429, and 500 through 599.
- Unix-compress acquisition now locks the current ncompress maxbits-9 behavior
  and rejects detectable partial terminal codes and invalid terminal padding
  before product parsing. Because `.Z` has no end marker, exact product
  validation and an optional caller digest remain authoritative.
- Acquisition byte limits now require positive integers at the public boundary.
- Multi-center SP3 acquisition now records a generally supported center outside
  its verified catalog era as `catalog_unavailable`; unrelated configuration
  and integrity errors remain terminal.
- Invalid or failing caller-supplied HTTP callbacks now return a typed terminal
  client failure instead of being retried or authorizing distributor fallback.
- Precompiled NIF archives now carry the project license and third-party
  attribution notice alongside the native library. Hex source packages and NIF
  archives also include the full Apache-2.0, ERFA BSD-3-Clause, IERS
  Conventions, libloading ISC, and SciPy BSD-3-Clause license texts required by
  the source and locked Rust dependency graph, plus exact public 0.33.1
  tide-derived sources.
- Precompiled-NIF release builds now pin action revisions, Elixir/OTP/Hex,
  Rust 1.92.0, the architecture-specific rustup bootstrap checksums, the
  source-build container digest, and the cross build tool revision; they require
  locked Cargo resolution and grant write permission only to the release-asset
  publication job.
- Updated the native backend to `sidereon` and `sidereon-core` 0.33.1.

## [0.33.0] - 2026-07-20

### Added

- Added product-aware `Sidereon.GNSS.Data.product_solution_class/2`, dated
  `default_sample_for_date/3`, core-derived exact product identities and
  distribution locations, and historical IGS final-SP3 naming support.
- Added `Sidereon.GNSS.SP3.ExactRequest`, `parse_exact/2`,
  `validate_exact/2`, declared epoch-count/start accessors, and explicit
  half-open/inclusive coverage results.
- Added size-limited Unix `compress` (`.Z`) decoding for historical CDDIS
  products.

### Changed

- Exact SP3 acquisition now validates mandatory SP3 structure, producing
  agency, declared and parsed start/count, requested cadence, regular epoch
  grid, and exact span before publishing bytes or provenance.
- Source and ultra-rapid candidate fallback now continues only after ordinary
  publication absence. Malformed content, parsing, digest, identity, cadence,
  span, caller configuration, and cache-integrity failures are terminal.
- IGS final SP3 uses the official short filename and CDDIS `.Z` layout before
  GPS week 2238, then the long filename and gzip layout. IGS broadcast
  navigation remains independently classified as `broadcast`.
- CODE SP3/clock/IONEX URLs are resolved by product family, and GFZ rapid-SP3
  sampling defaults are selected by date across the 2021 15-minute to
  five-minute transition.
- Catalog derivation now enforces the verified publication floors for ESA
  final, GFZ rapid, and IGS/ESA/GFZ ultra-rapid SP3. ESA and GFZ ultra-rapid
  defaults follow their historical cadence eras, including ESA's intraday
  transition between the 2025-02-02 0600 and 1200 issues. CDDIS rejects
  pre-week-2238 long-name SP3 identities instead of inventing archive paths.
- Updated the native backend to `sidereon` and `sidereon-core` 0.33.0.

### Compatibility

- Existing permissive `Sidereon.GNSS.SP3.parse/1` remains available, and the
  core's date-free sampling query is exposed as `Data.default_sample/2` for
  compatibility-oriented catalog inspection. Exact acquisition is
  intentionally stricter, and unsupported center/product combinations now fail
  before transport. This additive API and integrity-policy change requires a
  minor release.

## [0.32.0] - 2026-07-18

### Added

- Added `Sidereon.GNSS.Constellation.parse_navcen_html_at/2` and
  `merge_navcen_at/2` for deterministic UTC evaluation of NAVCEN forecast
  outages. Assessments retain the raw NANU fields, Outage Start cell, and a
  parsed half-open interval or explicit ambiguity; the existing clock-free
  parsing and merge APIs remain unchanged.
- The time-aware path recognizes active `UNUSUFN` notices as immediately
  unusable while preserving the legacy parser's pre-existing behavior.

### Changed

- Updated the native backend to `sidereon` and `sidereon-core` 0.32.0.

## [0.31.2] - 2026-07-16

### Added

- Merged-SP3 reports now retain a complete exact artifact identity and separate
  acquisition observations for every contributor, plus the shared versioned
  stable identity of the contributor set and merge policy. Mean/median input
  enumeration is canonicalized; precedence order is recorded and bound.
- Added `Sidereon.GNSS.SP3.merge_input_identity/2`,
  `Sidereon.GNSS.Data.merge_report_to_map/1`, `verify_merge_report/1`, and
  `fetch_merged_sp3_file_with_report/4` for validation, secret-free
  persistence, and file output without discarding provenance.
- Added the shared literal merged-SP3 canonicalization fixture and returns the
  complete core-canonical contributor list plus semantic precedence order.

### Changed

- Merged-SP3 candidate downloads now use the exact acquisition and atomic cache
  path. Existing unverifiable files in the legacy flat merged-SP3 cache are not
  accepted as provenance-bearing contributors.
- Latest-product aliases must prove their public catalog equivalence and exact
  artifact duration before publication. Persisted reports now reject unknown
  or inconsistent fields at every nested schema level, and authenticate the
  ordered requested-center partition across contributors and absent centers.
- Updated the native backend to `sidereon` and `sidereon-core` 0.31.2.

### Compatibility

- Existing `Contributor` construction and the path-only return from
  `fetch_merged_sp3_file/4` remain valid. The new report fields and report-
  retaining file helper are additive. Merged acquisition no longer trusts the
  former digest-only flat cache because it cannot prove exact artifact
  identity.

## [0.30.0] - 2026-07-16

### Fixed

- Publishes exact-product cache entries as immutable payload/archive/provenance
  transactions selected by one atomic digest-bound commit record. Cache hits
  cannot observe a mixed update after independent BEAM instances race or a
  process dies at a publication boundary.
- Delegates exact acquisition to the shared Rust transaction implementation.
  Its bounded advisory lock coordinates Linux and macOS processes; dead owners
  release automatically, waiters avoid a second acquisition, and abandoned
  transactions are removed only by a lock owner.
- Revalidates and atomically migrates valid 0.29.0-0.29.2 cache triples without
  reacquisition. Cache lock/write failures are terminal and never authorize a
  distributor change.

### Added

- Added the optional `:cache_lock_timeout_ms` acquisition option, defaulting to
  30,000 milliseconds.
- Added the documented `Sidereon.GNSS.ExactCache` transaction module and public
  full-identity cache-key derivation.

### Changed

- Updated the native backend to `sidereon` and `sidereon-core` 0.30.0. Full
  identity hashing now uses the same golden canonical key in all five
  interfaces.

## [0.29.2]

### Added

- Added `Sidereon.GNSS.Distribution.validate_exact_product_set/2`, a fail-closed
  gate for a declared exact identity inventory. Empty declarations,
  duplicates, missing products, and undeclared products are rejected.
- Exact-set comparison preserves prediction-tier identity. SP3
  observed/predicted timing remains sourced from the parser's authoritative
  record-flag summary.

### Changed

- Updated the native backend to `sidereon` and `sidereon-core` 0.29.2.

## [0.29.1]

### Fixed

- Fetches CODE predicted IONEX P1 and P2 products from their current official
  tier-specific HTTPS directories, retaining the requested identity year and
  exact filename across validated AIUB redirects.
- Routes the legacy IONEX helper through exact acquisition so downloaded and
  cached bytes receive the same date, issue, and cadence validation. Explicit
  legacy lookback continues only after typed not-published or offline-miss
  results; validation and transport failures remain terminal.
- Keeps P1 and P2 cache identities isolated even when their filenames match.

### Changed

- Updated the native backend to `sidereon` and `sidereon-core` 0.29.1.

## [0.29.0]

### Added

- Added exact SP3/IONEX acquisition that separates product identity from an
  ordered, caller-selected list of direct, NASA CDDIS/Earthdata, local-file,
  and in-memory sources.
- Added caller-supplied Earthdata bearer-token and netrc authentication,
  source-specific verified caches, retained archive bytes, structured failures,
  parsed semantic checks, and secret-free acquisition provenance.

### Fixed

- Accepts both binary and charlist results from OTP's user-cache-directory
  helper, preserving the default cache path across supported OTP versions.

## [0.28.1]

### Fixed

- Updated the native backend to `sidereon` and `sidereon-core` 0.28.1. CODE
  ultra-rapid products now use AIUB's current HTTPS download endpoint instead
  of the retired `ftp.aiub.unibe.ch` HTTP tree.
- Follows only AIUB's validated HTTPS handoff to its download host and public
  object store. Missing candidates retain the URL and HTTP status in merge
  diagnostics without claiming authoritative publication state.
- Updated the locked Mint HTTP dependency to 1.9.2, clearing the published
  HTTP/1 and HTTP/2 response memory-exhaustion advisories affecting 1.9.1.

## [0.28.0]

### Added

- Added per-cell SP3 precedence, optional deterministic outlier rejection,
  clock-outlier provenance, and observed/predicted epoch summaries.
- Added ultra-rapid product-pattern fallback with contributor provenance and
  complete merge-option forwarding through `fetch_merged_sp3/3`.

### Changed

- Updated the native backend to `sidereon` and `sidereon-core` 0.28.0.

### Fixed

- Hex source packages now include the Cargo workspace lockfile, use exact Rust
  registry pins, and clear verifier scratch directories before clean builds.

## [0.27.1]

### Fixed

- Updated the native backend to `sidereon` and `sidereon-core` 0.27.1. LAMBDA
  integer least-squares now returns `{:error, :invalid_input}` when an ambiguity
  or back-transformed candidate is outside the signed 64-bit integer lattice,
  instead of saturating the integer result and returning non-finite scores.

## [0.27.0]

### Added

- PROJ-compatible EGM96 15-arcminute GTX loading and vertical-grid
  interpolation through `Sidereon.Geoid`. Callers explicitly select fused or
  separately rounded multiply-add evaluation to match their reference PROJ
  build, and invalid coordinates return `ProjVgridshiftError` rather than
  panicking, clamping, or extrapolating.

### Changed

- Updated the native backend to `sidereon` and `sidereon-core` 0.27.0.

## [0.26.1]

### Security

- Updated `sidereon` and `sidereon-core` to 0.26.1, which rejects RINEX 2
  observation epoch headers that declare an oversized satellite count before
  processing continuation records. Malicious input could otherwise request an
  enormous allocation and terminate the BEAM VM. Core releases and binary
  artifacts 0.11.1 through 0.26.0 are affected. Published Sidereon Hex versions
  0.11.1 through 0.25.0 are affected; upgrade to 0.26.1.

## [0.26.0]

### Breaking

- Removed the unsound generic sequential-RTK innovation screen together with
  `ArcUpdateOptions.innovation_screen_sigma`,
  `ArcUpdateOptions.innovation_screen_min_rows`, the corresponding map-option
  aliases, and `ArcEpochSolution.innovation_screen`. The removed classifier
  divided residuals by measurement variance, omitted predicted-state
  covariance and shared-reference correlation, and treated carrier-phase
  events as ordinary row outliers. Sequential RTK now always assimilates the
  complete correlated double-difference block of all admitted rows; carrier
  anomalies remain under the causal slip/arc lifecycle.

### Fixed

- Updated the native backend to `sidereon-core` and the Rust facade 0.26.0.
  Near-polar ionospheric pierce-point evaluation now remains finite when
  rounding puts a valid latitude sine just outside `[-1, 1]`, and the locked
  Rust graph includes the `crossbeam-epoch` security fix.
- Release validation now builds the actual Hex tarball, verifies that its NIF
  crate pins `sidereon-core` only by a registry version, and forces
  a source build from the unpacked package through a throwaway consumer in a
  clean Rust-enabled container. The gate runs in pull-request CI and before
  tagged precompiled artifacts are published. The documented source-build
  instructions now include the consumer-side optional Rustler dependency.
- Audited every published Hex package from 0.8.0 through 0.25.0. Version 0.8.0
  is the only affected release: its source-build path pins a nonexistent
  `sidereon-core` git tag. Its precompiled path still works; consumers should
  upgrade to 0.25.0 or newer. Versions 0.9.0 through 0.25.0 already use
  registry pins and are not affected.

### Evaluation-bit stability

- The near-polar TEC correction intentionally changes affected pierce-point
  results from non-finite latitude/longitude values to finite values. Existing
  in-range TEC evaluations require no golden re-pin, and the ordinary
  sequential-RTK path remains bit-identical to its former no-screen execution.

## [0.25.0]

### Added

- Typed public structs for the RTK arc surfaces: sequential arc, static arc,
  wide-lane fixed, and ionosphere-free preparation results, plus typed arc
  config structs (map input still accepted).
- `Sidereon.GNSS.QC.raim_for_solution/2` as a first-class direct wrapper.
- `Sidereon.GNSS.SPP.spp_inputs_from_rinex_obs/3` and
  `solve_spp_from_rinex_obs/3`, mirroring the Rust facade conveniences.
- `Sidereon.GNSS.PreciseEphemeris.InterpolantArtifact` as a named public type
  over the existing artifact bytes/open/checksum calls.
- `Sidereon.GNSS.Ntrip.request_bytes/2` (and the `ntrip_request_bytes/2`
  facade-name alias) exposing the sans-I/O NTRIP request builder.
- Parity naming for estimation, terrain/geoid, SP3 precise-accessor, signal
  analysis, and fusion typed-input helpers, matching the other interfaces.

## [0.24.0]

### Added

- Direct post-solve RAIM (`Sidereon.GNSS.QC.raim/2`): residuals and geometry
  in, fault flag and test statistic out, including the for-solution overload.
  Docs state the weighting contract: pass per-satellite inverse-variance
  weights; unit weights on metre-scale residuals saturate the fault test.
- ARAIM results expose `available` (with `availability` kept as an alias), and
  geometry that cannot support the integrity budget now returns an unavailable
  result instead of an error, matching core 0.24.0 semantics.
- `Sidereon.Reliability` ARAIM parity with the other interfaces.

## [0.23.0]

### Added

- RTCM broadcast ephemeris decode for Galileo (1045/1046), BeiDou (1042), and
  QZSS (1044), with solver conversion, at parity with core's real-data
  validated decoders.
- Public multi-epoch static positioning (`solve_static`) with covariance,
  leave-one-out redundancy diagnostics, and robust weighting.
- Static PPP options: optional elevation cutoff and optional
  tropospheric-gradient estimation (off by default).
- Temporal-correlation covariance fields on static PPP solutions
  (`temporal_position_covariance`, scale factor, and correlation diagnostics).

## [0.22.0]

### Added

- Static PPP posterior position covariance (ECEF and ENU) on float and fixed
  solutions, with the posterior variance factor and applied scale factor.
- SP3 multi-center merge coordinate-label reconciliation (asserted equivalence
  and catalog Helmert), with merge-report audit fields.

### Changed

- Static PPP eliminates per-epoch receiver clocks for tractable day-length arcs,
  and scales result covariance by the posterior residual variance factor.

## [0.21.0]

### Added

- Fusion field mode (`Sidereon.GNSS.Fusion`): zero-velocity and zero-angular-rate
  updates with a stationarity detector, non-holonomic vehicle constraints,
  per-fix-status measurement weighting, and the IMU-to-body mounting matrix,
  all off by default with parity tests against core values.
- Multi-epoch reference-station static solve (`Sidereon.GNSS.RTK`): rover and
  reference observations in, one station coordinate with covariance and typed
  per-mode errors out, verified against a published ITRF station pair.

## [0.20.0]

### Added

- Carrier-phase RTK baselines built straight from raw RINEX
  (`Sidereon.GNSS.RTK.solve_static_rinex_rtk_baseline/5` and
  `Sidereon.GNSS.RTK.solve_wide_lane_fixed_rinex_rtk_baseline/5`): rover and base
  observations plus ephemeris and base coordinates in, float and wide-lane
  fixed baselines out with covariance and fix status, verified to millimeters
  against a published ITRF station pair.
- Position error metrics (`Sidereon.ErrorMetrics`): CEP, DRMS, 2DRMS, R95/R99,
  SEP, MRSE, per-axis sigmas, percentile radii with probability and validity,
  and the error ellipse, from ENU or ECEF covariances or a kinematic solution.

## [0.19.1]

### Added

- The GNSS/INS fusion surface (`Sidereon.GNSS.Fusion`): strapdown mechanization,
  loose and tight coupling with the robust update configuration, fixed-interval
  RTS smoothing over recorded fusion history, and static fusion, with parity
  tests against core values.

## [0.19.0]

### Added

- The no-IMU track filter and RTS smoother (`Sidereon.Estimation`):
  covariance-weighted constant-velocity filtering of position fixes so
  weak-geometry fixes cannot spike the track, with fixed-interval smoothing.
- Solid Earth and pole tide forces for numerical propagation, and station
  displacement corrections (solid tide, pole tide, ocean loading from BLQ).

## [0.18.0]

### Added

- GNSS/INS fusion (`Sidereon.GNSS.Fusion`): mechanization configuration, EKF
  and UKF filtering, loose and tight measurements, robust loose update
  options, the RTS smoother, time synchronization, and the serializable
  filter state.
- The deterministic scenario simulator (`Sidereon.GNSS.Scenario`):
  bit-reproducible synthetic observables plus the ground-truth term ledger.
- Closed-form signal analysis (`Sidereon.GNSS.Signal.Analysis`): spectra,
  spectral separation coefficients, DLL jitter, and multipath envelopes.

## [0.17.0]

### Added

- Uncertainty-aware geodesic geofencing (`Sidereon.Geofence`): containment and
  crossing probabilities from a position covariance, with hysteresis.
- Multi-epoch static positioning (`Sidereon.StaticPositioning`).
- Doppler velocity solve with receiver clock drift, and ECEF position
  covariance on receiver solutions.
- The one-call emission correction bundle (contiguous per-satellite arrays
  with typed coverage status).
- The precise-interpolant artifact: build once, evaluate zero-copy from bytes,
  checksummed.
- IONEX coverage policy: typed out-of-coverage results by default, explicit
  hold opt-in.

### Fixed

- Sample-backed SP3 interpolation reconstructs its node axis before time-scale
  conversion, closing the remaining boundary-node case on real converted
  epochs (consumer-verified).
- Tight-coupling measurement row signs and the transmit-time model; tight
  numeric behavior changes relative to 0.16.x, see the core changelog.

## [0.16.1]

### Fixed

- The geodesic module is now a first-party implementation; a transitive
  dependency of the previous release could not build on Windows.

## [0.16.0]

### Added

- Geodesic direct and inverse solvers on WGS84 (Karney) (`Sidereon.Geodesic`).
- Epoch-aware terrestrial reference frame catalog with published ITRF and ETRF
  Helmert parameter sets (`Sidereon.FrameCatalog`).
- EGM2008 geoid raster loading alongside EGM96 (`Sidereon.Geoid`).
- Spherical-harmonic geopotential force selection for numerical propagation
  (`Sidereon.Propagator`).
- CCSDS TDM parse and encode (`Sidereon.CCSDS.TDM`).
- Terrestrial-frame (ECEF) SP3 orbit fitting entries
  (`Sidereon.OrbitDetermination`).
- SGP4 post-decay validity latch, oblate-Earth shadow model option, and typed
  troposphere mapping validity errors.

### Fixed

- The core SP3 evaluation path: epoch bucketing no longer mis-serves the state
  from one second later at nodes sensitive to the GPS-UTC offset, and clock and
  position evaluation are now gated by an independent oracle against the parsed
  file text. Consumers of SP3 clock or state evaluation on 0.15.0 should
  upgrade.
- The terrain store surfaces skipped and void input as typed results instead of
  silent zeros.

### Changed

- Reliability marshaling takes both w-test noncentrality components from the
  core; `Sidereon.Format.TLE.encode/1` surfaces out-of-range catalog numbers as
  typed errors.

## [0.15.0]

### Added

- Position error metrics: CEP, R95/R99, drms/2drms, SEP, VEP, and the 1-sigma
  error ellipse from any solution covariance, with exact elliptical percentile
  radii and typed errors for non-positive-semidefinite input
  (`Sidereon.ErrorMetrics`).
- Classical reliability: per-observation minimal detectable bias and
  internal/external reliability over the shared ARAIM gain matrix, with
  zero-redundancy observations reported uncheckable (`Sidereon.Reliability`).
- SBAS protection levels per DO-229 with the MOPS tables frozen bit-exact
  (`Sidereon.GNSS.SBAS`).
- Composable perturbation forces for numerical propagation: zonal harmonics
  through J6, Sun/Moon third-body, solar radiation pressure, and the
  relativistic correction (`Sidereon.Propagator`).
- Batch least-squares orbit fitting against precise ephemerides with a
  per-satellite RTN residual ledger (`Sidereon.OrbitDetermination`).
- Power-law clock-noise identification per IEEE 1139 over the Allan-family
  deviations (`Sidereon.ClockStability`).
- Robust geodetic time series: MIDAS velocity, trajectory fitting, step
  detection, and network motion fields (`Sidereon.GeodeticTimeSeries`).
- Sidereal filtering with per-satellite orbit repeat lag and coverage-aware
  templates (`Sidereon.Sidereal`).
- Alpha-5 TLE catalog numbers and CelesTrak GP ingest in the core TLE/OMM
  path.

### Changed

- `Sidereon.Format.TLE.encode/1` surfaces catalog numbers beyond the TLE range
  as a typed error instead of raising.

## [0.14.0]

### Added

- Weak-geometry observability classification (`GeometryQuality`: rank,
  redundancy, conditioning, covariance-validated flags) on every solution.

## [0.13.0]

### Added

- Batched multi-satellite state interpolation, source localization (ToA/TDOA),
  and estimation/detection primitives (scalar Kalman, alpha-beta, NIS, MAD,
  CFAR).

## [0.12.0]

### Added

- Allan-family clock stability, ARAIM protection levels, sample-backed IONEX,
  batch terrain probes, the memory-mappable terrain store, SBAS decode
  extensions, and angular-separation utilities.

## [0.11.0] and [0.11.1]

### Added

- RINEX observation quality control, NTRIP client handling, NMEA 0183, and the
  geoid/vertical-datum surface.

## [0.10.1]

### Fixed

- DTED block-directory naming now matches production store layouts.
- Sample-ephemeris construction rejects non-finite derived epochs and clock
  values.

## [0.10.0]

### Added

- Astrodynamics coverage for anomaly conversions, analytic Kepler propagation,
  equinoctial and modified-equinoctial elements, solar beta angle,
  RIC/RTN/LVLH relative frames, Clohessy-Wiltshire motion, angular separation,
  position angle, general body observation, almanac events, atmospheric drag
  force, orbital decay, source-agnostic ephemeris grid sampling, and
  terrain/DTED lookup.
- GNSS DCB/OSB bias ingestion, SBAS augmentation with decode and corrected SPP,
  SSR/HAS real-time corrections, and robust SPP with a fault
  detection/exclusion driver.
- Cache-first data acquisition support for SP3, IONEX, CLK, NAV, and SRTM
  terrain to DTED products, using a single sans-IO core catalog and bit-exact
  hgt to DTED conversion.

### Changed

- Rust, Python, C, WASM, and Elixir interfaces now expose uniform capability
  parity for the 0.10.0 surface.
- GNSS constellation labels now use conventional styling: GPS, GLONASS, Galileo,
  BeiDou, QZSS, NavIC, and SBAS.

## [0.32.0] - 2026-06-16

### Added

- Opt-in `:strategy` option (`:reference` default, or `:canonical`) on the SP3 and
  broadcast `Positioning.solve/4`, `RTK.solve_float_baseline_epochs/3` /
  `solve_fixed_baseline_epochs/3`, and `PrecisePositioning.solve_float_epochs/3` /
  `solve_fixed_epochs/3`. `:canonical` selects the canonical (IERS/IGS-rigorous)
  estimation strategy from `astrodynamics-gnss` 0.21.0: full iterative light-time
  with the closed-form Sagnac correction and a consistent WGS84/ITRF basis for SPP,
  and a numerically rigorous square-root-information solve for RTK and PPP. The
  default is byte-identical to 0.31.0 (the reference-faithful result), proven by a
  default-equals-reference bit-for-bit test. An unknown value returns
  `{:invalid_option, :strategy}`; `:canonical` is refused on the robust-FDE path and
  on the RTK sequential-filter / wide-lane paths rather than silently ignored.

## [0.31.0] - 2026-06-16

### Changed

- Rebuilds the native solver on `astrodynamics-gnss` 0.20.0, whose SPP / RTK /
  PPP estimators are now consolidated onto one shared estimation substrate plus
  runtime-selectable named-recipe strategies. The consolidation is
  behavior-preserving: every solver result is bit-identical to 0.30.0 and all
  reference goldens are unchanged. No public API or numerical change.

## [0.30.0] - 2026-06-16

### Changed

- Rust-primary port: GNSS modeling that previously lived in the Elixir wrapper
  now lives in the `astrodynamics-gnss` crate behind an unchanged public API.

## [0.29.1] - 2026-06-15

### Changed

- `Sidereon.GNSS.SP3.merge/2` and `Sidereon.GNSS.Data.fetch_merged_sp3/3` now combine
  source products with different native epoch intervals by decimating the finer
  ones onto a common coarser grid (exact subset selection, no positional
  interpolation), instead of rejecting the merge. This lets ultra-rapid products
  published at different cadences be consensus-merged across the full center set
  (e.g. `fetch_merged_sp3(target, [:igs_ult, :cod_ult, :esa_ult, :gfz_ult],
  combine: :precedence, systems: [:gps], epoch_interval_s: 900)` - IGS/ESA at
  15 min, CODE/GFZ at 5 min - now returns `{:ok, %SP3{}, provenance}`). Inputs
  whose interval does not evenly divide the common grid are still rejected;
  same-interval merges are unchanged. Rides astrodynamics-gnss 0.18.0.

## [0.29.0] - 2026-06-15

### Added

- PPP per-range correction stack for the static float/fixed precise-positioning
  solve, all opt-in (no change to default behaviour):
  - `solid_earth_tide`: IERS DEHANTTIDEINEL station displacement.
  - `phase_windup`: demo5/RTKLIB carrier-phase wind-up (nominal yaw attitude),
    applied to the phase observable only.
  - `satellite_antenna`: satellite antenna PCO/PCV from an ANTEX file, iono-free
    combined, projected onto the line of sight.
  These ride `astrodynamics` 0.11.0 (analytic Sun/Moon in ITRS, corrected for an
  of-date precession double-count) and `astrodynamics-gnss` 0.17.0 (solid-earth
  tide kernel). The Sun/Moon and tide kernels are validated through the NIF
  against Skyfield/DE440 and IERS golden vectors.
- RINEX `SYS / PHASE SHIFT`: the parsed `correction_cycles` are now applied to
  the carrier-phase observable (previously parsed but never applied).
- GLONASS FDMA: `Sidereon.GNSS.Velocity` accepts a per-satellite carrier
  (`:carrier_hz_by_sat`) so a GLONASS Doppler is converted to range rate with its
  own slot frequency instead of a single global GPS L1 carrier.

### Documentation

- Clarified the IONEX rapid/predicted fetch story. The latest-available-day
  candidate fallback described in 0.28.0 is delivered by `fetch_ionex/3` (which
  walks candidate days newest-first), not by `fetch/2` on a single product, which
  is single-shot by design. The `mgex_ionex/3`, `rapid_ionex/2`, and
  `predicted_ionex/3` docs now point to `fetch_ionex/3` for fallback fetching.
- Documented that the CODE rapid GIM (`:cod_rap`) is a rolling-recent window on
  the AIUB `/CODE` root (current day not yet published; files older than roughly
  three days roll off), and that the predicted map (`:cod_prd1`) is preferred for
  same-day use.

## [0.28.0] - 2026-06-14

### Added

- Lower-latency CODE IONEX (global ionosphere TEC map) products in the data
  catalog, alongside the existing final `COD0OPSFIN`: `:cod_rap` (rapid GIM,
  `COD0OPSRAP`) and `:cod_prd1` / `:cod_prd2` (predicted GIM, `COD0OPSPRD`, the
  map for the requested UTC day and the day after). Final GIMs lag one to three
  weeks; the rapid and predicted maps resolve same-day / before-the-day over the
  AIUB CODE archive, so a near-real-time ionosphere map is now fetchable through
  the same path as the final IONEX. Rapid and predicted lines carry a
  latest-available-day candidate fallback, mirroring the SP3 ultra-rapid pattern.
  Single-product fetch only (no merge/combine). IGS rapid IONEX has no verified
  open mirror and remains in the no-open-mirrors set.

## [0.27.0] - 2026-06-14

### Fixed

- SP3 satellite-orbit interpolation (via `astrodynamics-gnss` 0.16.0): the
  position channel was a global cubic spline that erred ~200 m at the day
  boundary and across coverage gaps, invisible in double-differenced RTK (it
  cancels) but corrupting undifferenced precise positioning. Replaced with the
  IGS/RTKLIB-standard sliding-window Lagrange. Anyone using SP3-based
  undifferenced positioning should upgrade.

### Added

- A-priori Saastamoinen troposphere in the dual-frequency RTK path (matching
  RTKLIB `tropopt=saas`), improving short/medium-baseline fixes; default on,
  `troposphere: false` to disable.
- Precise-positioning foundation toward static-arc PPP: cycle-slip arc-splitting
  in the iono-free float solve, a RINEX clock (`.CLK`) reader, receiver-antenna
  PCO/PCV and SP3 satellite-clock relativity applied through a single
  per-one-way-range correction point, a configurable data-gap arc reset, and a
  post-fit residual screen. The ratio-test threshold now rejects values below
  1.0 (which would silently disable ambiguity validation).

### Changed

- Rides `astrodynamics-gnss` 0.16.0.

## [0.26.0] - 2026-06-14

### Added

- `Sidereon.GNSS.Positioning.solve/4` gains an opt-in `:huber` option: a
  crate-layer Huber/IRLS robust reweighting loop that recomputes each
  satellite's weight from its post-fit residual, down-weighting multipath and
  gross code outliers on cheap single-frequency receivers rather than excluding
  whole satellites. Tunable via `:huber_k`, `:huber_sigma` (MAD scale floor,
  default 5.0 m), and `:huber_max_iter`. Default off and byte-identical to the
  static elevation-weighted solve when unused. On the vendored GSDC Pixel-5
  arcs it improves the 3D median and p95 on every arc with no loss of
  availability.
- When `:huber` runs, `solution.metadata` carries `:huber` with the
  `outer_iterations` count and the `final_scale_m` (the last MAD robust scale);
  the key is absent on the default path.

### Changed

- Riding `astrodynamics-gnss` 0.15.0 / `astrodynamics` 0.10.0, which carry the
  robust-reweighting kernel.

## [0.25.0] - 2026-06-13

### Added

- `Sidereon.GNSS.Positioning.solve/4` accepts an opt-in `:robust` flag that routes
  the single-point solve through RAIM leave-one-out fault detection and
  exclusion. It requires a real measurement noise model: a `:weights` map with a
  positive, finite weight for every observed satellite (extra keys are ignored),
  or the explicit `:unsafe_unit_weights` escape hatch. Without a noise model it
  refuses (`{:error, {:robust_requires_noise_model, :no_weights}}`) rather than
  silently running unit-weight FDE, which degrades real receiver fixes. An
  exhausted-but-still-faulted search returns `{:error, {:fault_unresolved, statistic}}`,
  and the exclusion ledger is reported in `solution.metadata.fde`.
- `solve/4` accepts an opt-in `:coarse_search` that widens the cold-start
  convergence basin from a degraded or absent position prior by solving from a
  deterministic golden-spiral lattice of near-surface seeds and selecting the
  best redundant converged fix. It is mutually exclusive with `:robust`. Default
  off (`nil`) preserves the single exact solve.

### Notes

- All `solve/4` robust and coarse options are additive and default to current
  behavior; with neither set the solve is unchanged from 0.24.0. Malformed
  robust/coarse option values return tagged `{:error, _}` rather than raising.

## [0.24.0] - 2026-06-13

### Fixed

- `Sidereon.GNSS.Positioning.solve/4` no longer returns a fix that did not converge
  to a physical receiver position. A fix whose geocentric radius is outside the
  plausible band (for example a degenerate first step from the earth-center
  default seed, previously returned as a ~6.4e6 m "converged" position, or a
  wrong-root least-squares fix whose residuals are forced to zero by an exactly
  determined geometry) is refused with `{:error, {:implausible_position, radius_m}}`,
  and a converged-flagged fix with physically implausible post-fit residual RMS
  with `{:error, {:no_convergence, rms_m}}`. A rank-deficient geometry (no DOP
  cofactor inverse, which is also what lets a wrong-root mirror land on the
  plausible shell) is refused with `{:error, {:degenerate_geometry, :rank_deficient}}`.
  These are behavior changes: inputs that previously returned a bogus
  `{:ok, solution}` now return a tagged error.

### Added

- `solve/4` solution metadata now carries the geometry redundancy:
  `used_count`, distinct `systems`, `redundancy` (degrees of freedom,
  `used_count - (3 + systems)`), and `raim_checkable?`. An exactly determined
  fix (`redundancy < 1`) is now visibly unverifiable rather than appearing
  perfect at zero residual.
- `solve/4` accepts an optional `:max_pdop` ceiling: a rank-deficient or
  high-PDOP geometry is refused with `{:error, {:degenerate_geometry, pdop}}`,
  and a non-positive ceiling is `{:error, {:invalid_option, :max_pdop}}`.
- A real-arc Doppler-velocity regression gate for `Sidereon.GNSS.Velocity` on a
  cheap single-frequency phone arc (GSDC Pixel-5), checking receiver velocity
  against a finite-differenced truth track.

## [0.23.0] - 2026-06-13

### Added

- `Sidereon.GNSS.RTK.solve_widelane_filter_baseline_epochs/3`: a dual-frequency
  (L1/L2) sequential RTK filter. It resolves the Melbourne-Wubbena wide-lane
  integers per arc, forms the ionosphere-free narrow-lane observable, and runs
  the sequential fix-and-hold filter (including the convergence arming gate and
  the SD gauge constraint) on it. On the vendored PASA/SCOA L1/L2 arc it solves
  continuously and reaches a centimeter-class fixed solution. Available on both
  the Rust and Elixir kernels.

### Documentation

- Documented the `:ar_arming_sigma_m` convergence arming gate option and why it
  is opt-in by default.
- README install version, feature-table wording, and the example livebooks
  refreshed; the livebooks now install the hex release so they run from the
  Run-in-Livebook badge without a Rust toolchain.

## [0.22.0] - 2026-06-12

### Added

- `Sidereon.GNSS.RTK.solve_filter_baseline_epochs/3` accepts an opt-in
  `ar_arming_sigma_m` convergence arming gate: the per-epoch ambiguity search
  is attempted only once the baseline-block posterior standard deviation has
  converged to at most the threshold, so the sequential filter stops committing
  integers while the float state is still too loose to support a
  half-wavelength decision. The default (unset) preserves the always-armed
  behavior. Implemented in both kernels with a per-epoch bit-equality gate.

### Changed

- The reference single-difference ambiguity gauge constraint now applies to
  single-system arcs (previously multi-system only). The reference SD ambiguity
  is an unobservable gauge degree of freedom in any system count; on a long
  single-system arc with tight integer holds its pivot otherwise cancels to
  zero (a `:singular_geometry` failure). The gauge is a double-difference
  null-space constraint, so baselines and double differences are unchanged, but
  single-system sequential filter numerics now include it. Together with the
  arming gate, the continuous real-arc L1 filter resolves centimeter-class
  fixed solutions on the default ambiguity-hold sigma.

## [0.21.0] - 2026-06-12

### Added

- The Rust RTK filter kernel applies receiver antenna corrections
  (`:receiver_antenna_corrections`), previously accepted only by the `:elixir`
  kernel. PCO/PCV are projected in the double-difference row builder with
  op-for-op parity against the Elixir reference, gated for bit-equality across
  both kernels on the vendored PASA/SCOA real arc.

## [0.20.0] - 2026-06-13

### Added

- `dynamics_model: :velocity_propagated` - the filter's prediction mean
  advances by a caller-supplied per-epoch ECEF velocity (`:velocity_mps` on
  epochs); default remains constant-position. Bit-equality gated across both
  kernels.
- Optional per-epoch innovation screen (`:innovation_screen_sigma`,
  `:innovation_screen_min_rows`): rows with excessive normalized predicted
  residuals are excluded from the measurement update; epochs coast below the
  survivor floor. Implemented in both kernels with firing bit-equality gates
  and per-epoch screen metadata.
- `Sidereon.GNSS.Antex`: ANTEX 1.4 receiver-antenna parser (PCO/PCV with zenith
  and azimuth interpolation), gated against vendored reference values.
  Measurement-model application lands in a later release.

### Changed

- GNSS data downloads no longer use the deprecated Erlang `:ftp` transport,
  which is no longer started or listed as an application dependency.
- GNSS product URLs now resolve through verified open HTTP(S) archives:
  GFZ rapid/ultra via `isdc-data.gfz.de`, ESA final/ultra/IONEX via
  `navigation-office.esa.int`, IGS broadcast nav / IGS ultra / station OBS via
  `igs.bkg.bund.de`, and CODE products via AIUB at `ftp.aiub.unibe.ch`.
- Restored CODE products over AIUB plain HTTP: `{:cod, :sp3}` and
  `{:cod, :clk}` use `CODE_MGEX/CODE/<year>/COD0MGXFIN_...`, `{:cod, :ionex}`
  uses `CODE/<year>/COD0OPSFIN_...`, and `{:cod_ult, :sp3}` uses the recent
  `CODE/COD0OPSULT_...` product. AIUB does not offer HTTPS; transport
  integrity relies on the plain-HTTP channel for these public products.
- `Sidereon.GNSS.RTK.solve_filter_baseline_epochs/3` now defaults to the Rust
  RTK filter kernel. `:elixir` remains fully supported as the reference
  implementation.

### Removed

- Still-retired catalog products with no verified open HTTP(S) mirror:
  `{:grg, :sp3}`, `{:grg, :clk}`, `{:wum, :sp3}`, `{:wum, :clk}`,
  `{:grg_ult, :sp3}`, `{:grg_ult, :clk}`, and `{:igs, :ionex}` now return
  `{:error, {:no_open_mirror, {center, content}}}`.

### Notes

- The default ambiguity-hold sigma is unchanged (1.0e-4): a softer default
  (1.0e-3) cures a documented long-arc conditioning failure but measurably
  degrades clean kinematic accuracy (the sigma-sweep gate caught it), so the
  softer value remains an explicit per-arc option pending a proper
  constraint-conditioning capability. See the C+D measurement report.

## [0.19.0] - 2026-06-12

### Changed

- `filter_kernel` now defaults to `:rust`. The Elixir path remains fully
  supported as the reference implementation; every kernel capability is gated
  by bit-equality (`===`) trace tests against it.
- The FTP transport was removed (`:ftp` is deprecated and removed in OTP 30).
  GFZ/ESA/BKG products moved to verified HTTPS archives; CODE (AIUB) products
  are served over plain HTTP (AIUB offers no TLS); products with no open
  mirror return `{:error, {:no_open_mirror, {center, content}}}`.

### Added

- GSDC moving-rover oracle fixtures generated with RTKLIB-demo5 (four
  pre-registered arcs, committed generators, ratio test enabled) and the
  pre-registered moving-rover gate specification with measurement report.
- Multi-GNSS oracle regenerated with GLONASS ephemerides present
  (BRDC00WRD GREC nav); oracle gates tightened to exact fixed-epoch equality.
- Early `{:unsupported_widelane, :multi_gnss}` rejection for multi-GNSS
  dual-frequency widelane input.

## [0.18.0] - 2026-06-12

### Added

- `Sidereon.GNSS.RTK.solve_filter_baseline_epochs/3` now supports multi-GNSS RTK
  filter epochs with per-system reference satellites. GLONASS can be kept in the
  float solution via `:float_only_systems` while GPS/Galileo/etc. remain
  eligible for integer search and hold.
- The sequential RTK filter accepts `:process_noise_baseline_sigma_m` for
  kinematic baseline tracking. The default remains the static filter.
- Added four vendored RTKLIB oracle fixtures for the WTZR/WTZZ real arc,
  covering broadcast/precise and static/kinematic RTK tracks, with the generator
  configs and conversion script checked in with the fixtures.

### Fixed

- Fixed cold-start fixed epochs so the reported fixed solution uses the
  ambiguity-conditioned baseline from the same epoch instead of reporting the
  float baseline while marking the epoch fixed.

### Tests

- Added `===` bit-equality gates between the Elixir RTK filter path and the Rust
  NIF kernel for multi-GNSS references, GLONASS float-only handling, kinematic
  process noise, gauge constraints, held ambiguities, and cold-start fixes.
- Added a sigma-sweep RTK gate that exercises the filter across the measurement
  variance settings used by the real-arc parity tests.
- Multi-GNSS input to `solve_widelane_fixed_baseline_epochs/3` is rejected
  early with `{:unsupported_widelane, :multi_gnss}` (single-constellation
  scope; previously failed late at the delegated fixed solve).

## [0.17.0] - 2026-06-11

### Added

- `Sidereon.GNSS.RTK.solve_filter_baseline_epochs/3` gains an opt-in Rust filter
  kernel via `filter_kernel: :rust` (default remains `:elixir`). The kernel
  reproduces the Elixir sequential RTK information filter - iterated
  Gauss-Newton update with correlated double-difference measurement covariance,
  SD→DD ambiguity transform, LAMBDA search-and-hold, and the elevation-weighted
  / RTKLIB stochastic models - and is verified epoch-for-epoch against the
  Elixir path on real Wettzell arcs. Existing callers are unaffected.

### Changed

- The native NIF now builds against the published `astrodynamics-gnss` 0.10.0
  crate (was a git-rev pin), which carries the RTK filter kernel. The kernel
  hot path holds a measured baseline of ~210k single-core solves/sec on a
  6-satellite epoch with a CI-gated allocations-per-solve regression bound.

## [0.16.1]

### Fixed

- The geodesic module is now a first-party implementation; a transitive
  dependency of the previous release could not build on Windows.

## [0.16.0] - 2026-06-10

### Added

- RTK fixed-baseline solving can now run an opt-in normalized-residual gate
  before integer search. When enabled, the solver excludes the worst offending
  satellite up to a bounded cap, re-solves, and reports the exclusions in
  solution metadata; if the residuals still fail, it returns a tagged
  `:residual_validation_failed` error with the offending residual.
- RTK float and fixed baseline solvers now accept `:elevation_mask_deg`, which
  removes satellites below the base-station elevation mask before reference
  selection and ambiguity construction. Masked satellites are reported in
  solution metadata.
- `Sidereon.GNSS.RTK.solve_filter_baseline_epochs/3` adds a sequential static RTK
  information filter: it carries baseline/ambiguity covariance epoch to epoch,
  attempts LAMBDA ambiguity fixing from the posterior covariance, and holds
  accepted integers with a configurable pseudo-measurement. The filter carries
  RTKLIB-style single-difference ambiguity states, searches/holds the
  corresponding double-difference integer combinations, and seeds the
  single-difference ambiguities from phase-code differences rather than starting
  every ambiguity at zero.
- Sequential RTK epoch metadata now includes integer-search diagnostics
  (`integer_best_score`, `integer_second_best_score`, `integer_candidates`, and
  `ambiguity_search`) so parity/debug gates can inspect the posterior ambiguity
  vector, covariance, and postfit residuals at each fix attempt.
- RTK float/fixed/filter baseline solvers accept `stochastic_model: :rtklib`
  for RTKLIB's floor-plus-elevation single-difference variance shape. The
  default remains `:simple`.
- RTK baseline epochs may now carry receiver-specific
  `:base_satellite_positions_m` and `:rover_satellite_positions_m` maps for
  transmit-time satellite positions. When omitted, the solvers keep the previous
  shared `:satellite_positions_m` behavior.
- RTK float/fixed/filter baseline solvers now apply the first-order Sagnac
  Earth-rotation range correction by default (`sagnac: true`), with
  `sagnac: false` available for synthetic Euclidean fixtures.
- `Sidereon.GNSS.RINEX.Observations.antenna_delta_hen/1` exposes the parsed
  `ANTENNA: DELTA H/E/N` receiver antenna offset so real RTK gates and
  consumers can derive antenna-reference-point baselines from the observation
  product itself.
- `Sidereon.GNSS.RINEX.Observations.phase_shifts/1` exposes parsed
  `SYS / PHASE SHIFT` carrier correction metadata for correction-model and
  RTK parity work.

### Fixed

- The sequential RTK filter now starts a fresh ambiguity arc when a satellite
  reappears after an outage (set below the horizon, or lost lock without an LLI
  flag). Previously only an explicit LLI cycle slip broke an arc, so a re-risen
  satellite reused its pre-outage carrier-phase ambiguity - a stale integer that
  could differ from the truth and corrupt the static baseline. Re-acquisition is
  now always treated as a new arc, independent of the `:on_cycle_slip` policy;
  continuous arcs are unaffected.
- RTK APIs now reject unknown/misspelled options at the public boundary instead
  of silently falling back to defaults, and RTK residual finalization returns a
  tagged error if an internal row set is missing either the code or phase member
  of a double-difference pair. Fractional-epoch helpers in broadcast and SPP
  positioning also no longer carry dead error clauses that produced
  warnings-as-errors failures on newer Elixir compilers.

### Tests

- Added a vendored WTZR/WTZZ real RTK oracle fixture generated with RTKLIB
  `rnx2rtkp`. The fixture pins the L1+broadcast fix-and-hold reference target
  (119/120 fixed, first fix at 2020-06-25 00:00:30 GPST, millimetre final ARP
  baseline error) plus L1 instantaneous, L1 float, and L1/L2 comparison
  summaries. The provenance now records that RTKLIB defaults to broadcast
  ephemeris unless `pos1-sateph = precise` is set, so this fixture is not
  mislabeled as an SP3 parity oracle.
- Added a separate RTKLIB precise-mode fixture for the same WTZR/WTZZ arc,
  generated with `pos1-sateph = precise`, a CODE final SP3 orbit, and a
  CNES/CLS RINEX clock. The provenance records RTKLIB 2.4.2's lowercase `.sp3`
  staging requirement and pins that the precise run fixes the same 119/120
  epochs as the broadcast reference.
- The real WTZR/WTZZ RTK gate now builds receiver-specific transmit-time
  satellite-position maps and verifies the corrected geometry against committed
  fixture targets: the two-epoch prefix fixes below 1 cm, the 120-epoch
  single-frequency partial-AR path fixes a safe subset below 1 cm, and the
  dual-frequency wide-lane/narrow-lane path fixes the full set below 1 cm.

## [0.15.1] - 2026-06-09

### Fixed

- The internal integer least-squares search wrappers now reject malformed
  covariance dimensions with tagged errors before entering the NIF, and map the
  Rust kernel's non-finite/search-limit failures explicitly. Undersized matrices
  no longer panic the NIF, and oversized matrices are no longer silently
  truncated to a submatrix.

## [0.15.0] - 2026-06-09

### Fixed

- `Sidereon.GNSS.SP3.merge/2` and `Sidereon.GNSS.Data.fetch_merged_sp3/3` now reject
  heterogeneous SP3 merge inputs conservatively instead of emitting a corrupt
  union product: mixed epoch intervals must be resampled before merge (or match
  a requested `:epoch_interval_s`), coordinate-system labels must match exactly,
  and `combine: :precedence` selects one source per satellite arc rather than
  switching centers between adjacent epochs. Merge callers can also restrict the
  output with `:systems` (for example `[:gps]`).

### Added

- `Sidereon.GNSS.Constellation.health_timeline/2`, `health_state/1`, and
  `health_timeline_to_map/1` build deterministic health/outage intervals from
  timestamped catalog snapshots. The timeline reuses `diff/2` for snapshot
  transitions, reports derived health-state changes, preserves source metadata
  (including NAVCEN/NANU fields), supports stale-snapshot detection for catalog
  watchers, and serializes to a versioned map for notification/state files.

## [0.14.1] - 2026-06-09

### Fixed

- Re-published the 0.14.x release line with precompiled-NIF checksums matching
  the final GitHub release assets built against `astrodynamics-gnss` 0.9.4. The
  0.14.0 package was published before the final checksum file was committed, so
  supported platforms could reject the downloaded precompiled archive and fall
  back poorly. No API or numerical behavior changed from 0.14.0.

## [0.14.0] - 2026-06-08

### Added

- `Sidereon.GNSS.SP3.to_iodata/2` serializes an `%Sidereon.GNSS.SP3{}` product back to
  standard SP3-c / SP3-d text - the inverse of the reader, so a read → `merge/2`
  → write pipeline emits a single standard SP3 file any reader consumes. Pure and
  deterministic; header fields are derived from the product; a satellite absent
  at an epoch is written as the SP3 missing-orbit sentinel (so a quarantined
  merge cell re-reads as missing, never a fabricated position). Round-trips to
  SP3 format precision (mm / sub-ns) for position-only and position+velocity,
  multi-constellation products.
- `Sidereon.GNSS.Data.write_sp3/3` writes a product to disk with the fetch layer's
  atomic-commit discipline (same-directory temp file + `File.rename/2`), with an
  optional `gzip: true` for the gzipped-archive shape. Unblocks persisting a
  merged product, which was otherwise only an in-memory handle.
- `Sidereon.GNSS.Data.fetch_merged_sp3_file/4` composes `fetch_merged_sp3/3` and
  `write_sp3/3` into one call - fetch the merged current-day product from several
  ultra-rapid centers and persist it to a standard SP3 file, returning
  `{:ok, path, report}` so a live-latency product feeds the cache / observables /
  positioning layers with no network at solve time.
- `Sidereon.GNSS.RTK.solve_widelane_fixed_baseline_epochs/3` now supports
  `partial_ambiguity_resolution: true`. When the full narrow-lane set fails the
  ratio test, a bounded largest-first exhaustive subset search (run only after
  the greedy ranking finds nothing) accepts the highest-ratio subset of the
  largest size that passes the **unchanged** ratio threshold. Holding the
  widelane integers fixed collapses the per-satellite bias, so the dual-frequency
  partial fix safely covers a larger subset than the single-frequency partial -
  on the real Wettzell arc, a 6-satellite fix (ratio 4.27, 4.4 cm baseline error)
  compared with the single-frequency 4. The full-set refusal and single-frequency
  behavior are unchanged.

### Fixed

- `Sidereon.GNSS.Data` now starts the Erlang `:ftp` transport itself before its
  first FTP fetch (the GSSC/MGEX archives are FTP). A consumer that used Sidereon
  without starting the `:sidereon` application tree (an escript, a bare script, a
  release that did not start the dep) previously crashed with
  `(EXIT) no process: :ftp_sup`; it no longer has to start Erlang transports by
  hand.
- `Sidereon.GNSS.SP3.merge/2` now treats equivalent IGS reference-frame
  realizations as compatible: `IGS20` / `IGb20` / `IGc20` are the same
  ITRF2020-based IGS frame (the middle letter is the product/realization line,
  not a datum), so products labeled differently across centers merge instead of
  failing with `{:incompatible_sources, "mismatched coordinate systems"}`. A
  genuinely different datum (e.g. `IGS14` vs `IGS20`) is still rejected.

## [0.13.0] - 2026-06-08

### Added

- `Sidereon.GNSS.Data.ops_ultra_sp3/3` and `ops_ultra_clk/3` add the ultra-rapid
  precise-product tier to the offline-safe catalog/fetch layer. The catalog now
  derives anonymous GSSC archive names and URLs for `IGS0OPSULT`, `COD0OPSULT`,
  `ESA0OPSULT`, `GFZ0OPSULT`, and `GRG0OPSULT` SP3 products (plus `GRG0OPSULT`
  clocks), including sub-daily issue times, `02D` spans, per-center sampling,
  and latest-available issue fallback before a target epoch.
- `Sidereon.GNSS.Data.fetch_merged_sp3/3` fetches the same SP3 product from several
  centers in precedence order, tolerates not-yet-published or missing centers,
  and returns one merged `Sidereon.GNSS.SP3` plus provenance and merge-audit
  metadata. One available center is returned as a flagged single-source result;
  zero available centers returns `{:error, {:no_products, reasons}}`; centers
  that cannot be combined (mismatched time scale / coordinate-system frame)
  return `{:error, {:incompatible_sources, %{centers:, reason:}}}` rather than
  leaking a raw merge error.

## [0.12.0] - 2026-06-08

### Added

- `Sidereon.GNSS.SP3.merge/2` merges several SP3 products from different analysis
  centers into one consistent precise-ephemeris dataset. Coverage is the union
  across satellite×epoch (a satellite present in any input is present in the
  output, filling a single center's dropouts); overlapping records are resolved
  by robust consensus - the largest subset of centers agreeing within tolerance
  is combined (`:mean`, `:median`, or `:precedence`), disagreeing centers are
  recorded as outliers, and a cell with no agreeing subset is quarantined rather
  than averaged. Pure and deterministic; returns the merged product plus an audit
  report (`:quarantined`, `:single_source`, `:position_outliers`).
- `Sidereon.GNSS.SP3.clock_reference_offset/3` and
  `Sidereon.GNSS.SP3.align_clock_reference/3` expose the clock-datum primitive:
  precise clock products from different centers are referenced to different
  station/ensemble clocks, so their raw clocks differ by a per-epoch common
  offset. The first estimates that offset (robust median over common satellites);
  the second returns a copy of a product with its clocks shifted onto a
  reference's datum so the two are directly comparable. Positions need no such
  treatment.
- `Sidereon.GNSS.BroadcastComparison` now reports `clock_datum_removed_rms_m` /
  `clock_datum_removed_max_m` alongside the raw clock statistics: the per-epoch
  common reference-clock offset (median over satellites) is removed to give the
  actual signal-in-space clock error, several times smaller than the raw value.
- `Sidereon.GNSS.Ephemeris.sample/3` samples a precise (`Sidereon.GNSS.SP3`) or
  broadcast (`Sidereon.GNSS.Broadcast`) ephemeris over an epoch window into a
  unified per-satellite, per-epoch table of ECEF position and clock bias - the
  same call shape for either source, with out-of-coverage cells reported as an
  explicit `:no_ephemeris` gap rather than extrapolated.
- `Sidereon.GNSS.Broadcast.position/3` evaluates a single satellite's broadcast
  ECEF position and clock at an epoch (IS-GPS-200 LNAV, Galileo OS-SIS-ICD,
  BeiDou BDS-SIS-ICD).
- `Sidereon.GNSS.BroadcastComparison.compare/4` (and the `mix gnss.broadcast_diff`
  task, with a `--system` selector) computes per-satellite broadcast and precise
  orbit and clock differences (3D plus radial/along/cross RMS and max) over a
  window - the standard broadcast ephemeris accuracy check. Validated over a full
  UTC day against the IGS combined broadcast (`BRDC00IGS`) and CODE MGEX final
  precise orbits (`COD0MGXFIN`): GPS LNAV ~1.4 m, Galileo I/NAV ~0.9 m, BeiDou
  ~2.5 m orbit RMS.
- `Sidereon.GNSS.RTK.solve_float_baseline_epochs/3` and fixed RTK solvers now
  accept `code_smoothing: true` to apply per-receiver/per-ambiguity-arc Hatch
  carrier smoothing to code observations before forming double differences.
  The real Wettzell RTK gate verifies the smoothing reduces code residual RMS
  while still refusing unsafe integer fixes.
- `Sidereon.GNSS.RTK.solve_fixed_baseline_epochs/3` now supports opt-in partial
  ambiguity resolution with `partial_ambiguity_resolution: true`. When the full
  ambiguity set fails the ratio test, Sidereon tries confidence-ranked subsets and
  re-solves with the accepted subset fixed while rejected ambiguities remain
  float-estimated. The real Wettzell RTK gate now verifies a safe four-ambiguity
  partial fix improves the L1 baseline while the unsafe full-set fix remains
  rejected.

### Changed

- GNSS integer ambiguity fixing now uses a complete bounded integer
  least-squares scan over the caller's `integer_search_radius_cycles`, scored by
  the exact ambiguity covariance inverse. Fixed-solution metadata reports
  `integer_method: :bounded_ils` (or
  `:widelane_narrowlane_bounded_ils`) for this path.
- The default integer candidate cap for precise positioning and RTK fixed
  solvers is now `200_000`, enough for the default radius-1 search with up to 11
  ambiguities.
- `Sidereon.GNSS.RTK.solve_float_baseline_epochs/3` and fixed RTK solvers now use
  non-reference satellites on the epochs where they are available instead of
  dropping a satellite from the entire arc when it is absent from one epoch. The
  reference satellite is still required across the arc.

### Fixed

- GNSS integer ambiguity fixing no longer treats a missing runner-up lattice
  candidate as infinite ratio confidence; one-candidate searches now return
  `integer_status: :not_fixed`.
- `Sidereon.GNSS.SP3.position/3` (and everything built on it, including
  `Sidereon.GNSS.Observables` and the ephemeris sampler) now refuses an epoch
  beyond the product's node coverage with an `epoch out of range` error instead
  of silently extrapolating the interpolation spline to a non-physical position.
  Queries within one sampling step of the ends still interpolate; in-coverage
  results are bit-for-bit unchanged.

## [0.11.0] - 2026-06-08

### Added

- `Sidereon.GNSS.PrecisePositioning.solve_fixed_epochs/3` now reports
  `metadata.ambiguity_search` diagnostics (satellite order, float ambiguities,
  ambiguity covariance, and inverse covariance in cycles) so callers can audit
  the LAMBDA integer decision against the same lattice metric.
- `Sidereon.GNSS.PrecisePositioning` now accepts `elevation_weighting: true` on
  float, multi-epoch, and fixed solves, scaling code and phase row sigmas by
  `1 / sin(elevation)` for a simple real-data stochastic model that down-weights
  low-elevation observations.
- `Sidereon.GNSS.RTK.double_differences/3` for deterministic base/rover
  code-and-carrier double differences, the RTK measurement primitive that
  cancels receiver clocks and common short-baseline satellite errors before
  baseline estimation.
- `Sidereon.GNSS.RTK.solve_float_baseline_epochs/3` for static float RTK baseline
  estimation from supplied satellite ECEF positions and multi-epoch
  code/carrier double differences, holding one float ambiguity per
  non-reference double-difference arc. The float solution now exposes the
  double-difference ambiguity covariance and inverse covariance in metres.
- `Sidereon.GNSS.RTK.solve_fixed_baseline_epochs/3` for LAMBDA-fixed RTK baseline
  estimation. It starts from the float RTK baseline, fixes double-difference
  carrier ambiguities with the same correlated covariance used by the float
  solve, and re-solves the baseline with those integers held fixed.
- `Sidereon.GNSS.RTK.solve_fixed_baseline_epochs/3` now accepts
  `ambiguity_offset_m`, so fixed RTK ambiguities can be modeled as
  `offset + integer * wavelength`. This is the hook needed for
  wide-lane-fixed / narrow-lane dual-frequency RTK workflows.
- `Sidereon.GNSS.RTK.solve_widelane_fixed_baseline_epochs/3` for dual-frequency
  RTK fixing. It estimates Melbourne-Wubbena wide-lane double-difference
  integers, converts the arc to ionosphere-free narrow-lane measurements, then
  runs the existing correlated LAMBDA baseline solve with the wide-lane offsets
  held fixed.
- `Sidereon.GNSS.RTK.solve_float_baseline_epochs/3` and
  `solve_fixed_baseline_epochs/3` now understand carrier-phase arc identities:
  map observations may carry `:ambiguity_id`, and LLI loss-of-lock can be
  handled with `on_cycle_slip: :error | :drop_satellite | :split_arc`. Split
  arcs reset the affected double-difference ambiguity while residuals keep the
  physical satellite id.
- `Sidereon.GNSS.RTK.solve_float_baseline_epochs/3` and
  `solve_fixed_baseline_epochs/3` now accept `elevation_weighting: true`, which
  scales each undifferenced measurement sigma by
  `1 / max(sin(elevation), 0.05)` before propagating the correlated
  double-difference covariance.
- `Sidereon.GNSS.PrecisePositioning.solve_widelane_fixed_epochs/3` now supports
  `on_cycle_slip: :split_arc`, which resets a satellite's carrier ambiguity at
  detected cycle slips and keeps any post-slip fragments long enough for
  wide-lane fixing. Split fragments are reported in
  `metadata.split_cycle_slip_arcs` and use suffixed ambiguity ids such as
  `"G21#2"` in `used_sats` and the ambiguity maps.

### Changed

- `Sidereon.GNSS.PrecisePositioning.solve_fixed_epochs/3` now uses an
  LDL-consistent forward recursion for the decorrelated LAMBDA sphere search.
  This fixes the zero-candidate search miss on noisy real arcs without an
  original-space substitute path: those arcs now return a `FixedSolution` with
  `metadata.integer_status == :not_fixed` when candidates exist but fail the
  ratio test.
- `Sidereon.GNSS.RTK.solve_float_baseline_epochs/3` now propagates the
  non-diagonal double-difference measurement covariance into the normal
  equations and ambiguity covariance instead of treating DD rows that share a
  reference satellite as independent.
- `Sidereon.GNSS.RTK.solve_float_baseline_epochs/3` now chooses the
  highest-average-elevation common satellite as the default reference, with a
  deterministic satellite-id tie-break. `double_differences/3` still defaults to
  the lexicographically first common satellite because it has no geometry.

## [0.10.0] - 2026-06-07

### Added

- `Sidereon.GNSS.IonosphereFree.iono_free_phase/4` and
  `iono_free_phase_cycles/4` for PPP/RTK-facing first-order ionosphere-free
  carrier-phase combinations, plus `Sidereon.GNSS.CarrierPhase.phase_meters/2`,
  `code_minus_carrier/3`, and `smooth_iono_free_code/2` for code-carrier
  diagnostics and dual-frequency divergence-free Hatch smoothing.
- `Sidereon.GNSS.PrecisePositioning.solve_float/4`, a first float-ambiguity
  carrier-phase estimator for one SP3-backed epoch from ionosphere-free code and
  phase observations. It estimates receiver ECEF position, clock, and one float
  ambiguity per satellite, exposing residuals and metadata for later PPP/RTK
  layers.
- `Sidereon.GNSS.PrecisePositioning.solve_float_epochs/3`, a static multi-epoch
  float carrier-phase estimator that holds one ambiguity per satellite across an
  arc while estimating one receiver clock per epoch. This is the bridge from
  single-epoch float positioning toward PPP/RTK ambiguity fixing.
- `Sidereon.GNSS.PrecisePositioning.solve_fixed_epochs/3`, an integer-fixed
  multi-epoch carrier-phase estimator. It starts from the float arc, builds the
  ambiguity covariance from the float normal matrix, runs LAMBDA integer
  decorrelation plus a covariance-weighted integer sphere search on explicit
  caller-supplied wavelengths, then re-solves receiver position and epoch clocks
  with the selected ambiguities held fixed. The fixed solution reports the
  integer method, ratio-test status, weighted scores, and evaluated candidate
  count.
- `Sidereon.GNSS.PrecisePositioning.solve_widelane_fixed_epochs/3`, a
  dual-frequency convenience layer that fixes Melbourne-Wubbena wide-lane
  integers first, then uses LAMBDA on the remaining narrow-lane integer while
  returning both ambiguity sets.
- `Sidereon.GNSS.PrecisePositioning` can now apply an opt-in a-priori
  Saastamoinen/Niell tropospheric slant delay to ionosphere-free code and phase
  observations (`troposphere: true` with surface meteorology options), including
  the float, multi-epoch, and fixed-ambiguity solve paths.
- `Sidereon.GNSS.PrecisePositioning.solve_float_epochs/3` and
  `solve_fixed_epochs/3` can now estimate one residual zenith troposphere delay
  over a static arc (`estimate_ztd: true`, with `troposphere: true`), reporting
  `ztd_residual_m` and `metadata.ztd_estimated`.
- `Sidereon.GNSS.PrecisePositioning.solve_widelane_fixed_epochs/3` accepts
  `on_cycle_slip: :drop_satellite` to remove slipped satellite arcs before the
  wide-lane / narrow-lane solve. The default remains `:error`; dropped satellites
  are reported in `metadata.dropped_cycle_slip_sats`.

### Changed

- `Req` is now a required dependency. Network-backed features (`CelesTrak`,
  `Sidereon.GNSS.Data`, NAVCEN constellation status) are first-class Sidereon
  capabilities, and making the HTTP client required keeps consumer compiles
  warning-free.
- The LAMBDA integer search now shrinks its live search bound to the current
  second-best candidate, so `solve_fixed_epochs/3` keeps the same integer
  decision and ratio-test semantics while visiting far fewer complete
  candidates.
- `Sidereon.GNSS.PrecisePositioning.solve_fixed_epochs/3` now reports an empty
  LAMBDA sphere-search result as `{:error, {:no_integer_candidates, count}}`
  instead of conflating it with the `:too_many_integer_candidates` cap.

## [0.9.2] - 2026-06-06

### Added

- `Sidereon.GNSS.Constellation.diff/2` and `changed?/1` for deterministic
  snapshot-to-snapshot catalog comparisons keyed by `{system, prn}`. The diff
  reports added/removed PRNs plus NORAD, SP3 id, SVN, activity, and usability
  changes in structured lists.
- GLONASS FDMA carrier-phase wavelengths. `Sidereon.GNSS.RINEX.Observations`
  exposes the parsed `GLONASS SLOT / FRQ #` channel map and `phases/3` now
  derives carrier frequency, G1/G2 wavelengths, and metre phases for GLONASS
  satellites with a channel entry, so `Sidereon.GNSS.CarrierPhase` can process
  real GLONASS phase arcs instead of skipping them.
- `Sidereon.GNSS.ReducedOrbit` and `Sidereon.GNSS.ReducedOrbit.Piecewise` can now fit
  and drift against `%Sidereon.Elements{}` TLE/OMM sources by sampling SGP4 over the
  requested window (TEME → GCRS → ECEF, UTC scale). This closes the LEO reduced
  orbit source path without changing the Rust reduced-orbit numerics.

## [0.9.1] - 2026-06-05

### Added

- Rustler precompiled-NIF packaging support. Release tags now build GitHub
  Release archives for common Linux/macOS/Windows targets, and the Hex package
  will include `checksum-*.exs` so supported users do not need a local Rust
  toolchain. If no checksum file is present, Sidereon source-builds instead of
  trying to download missing assets; `SIDEREON_BUILD=1` remains the explicit
  source-build escape hatch.
- **`Sidereon.GNSS.CarrierPhase`** - dual-frequency carrier-phase combinations and
  the quality tooling on them: geometry-free (`L1 - L2`), wide-lane wavelength,
  narrow-lane code, Melbourne-Wübbena, arc-wise cycle-slip detection (LLI bit,
  geometry-free step, and Melbourne-Wübbena step, with documented thresholds),
  and the single-frequency Hatch carrier-smoothed code (with slip/LLI reset).
  GPS/Galileo/BeiDou; GLONASS satellites are skipped (FDMA wavelengths not yet
  derived). Builds on the newly exposed phase observations; no crate change.
- `Sidereon.GNSS.RINEX.Observations.values/3` and `phases/3` - expose the raw RINEX
  observations for an epoch (pseudorange, carrier phase, Doppler, signal strength
  with their LLI/SSI), and a carrier-phase convenience that adds the wavelength
  and the phase in metres for GPS/Galileo/BeiDou bands (`band_frequency_hz/2` is
  public; GLONASS FDMA wavelengths are not yet derived). `values/3` takes a
  `:codes` per-system filter so only the requested systems/codes cross the NIF
  boundary. This unlocks carrier-phase combinations without a parser change.
- `Sidereon.GNSS.Constellation.validate_sp3!/2` - a build-time validation gate that
  returns `:ok` or raises `ArgumentError` describing the findings (e.g. a
  stale-active PRN that is active and usable in the catalog but missing from a
  current SP3 product). Intended for catalog-build automation, not the runtime.
- Python/georinex/scipy oracle gates for the recent Sidereon-only GNSS layer:
  raw RINEX `values/3` / `phases/3`, `CarrierPhase` combinations/slip/Hatch
  smoothing, `IonosphereFree` coefficients and combinations, `GNSS.QC`
  weighting/chi-square thresholds, `GNSS.Observables.predict/5`, C/A
  code/correlation/acquisition, LNAV parity/subframe synthesis,
  visibility/DOP, velocity, DGNSS, `SolutionReport`, and `ReducedOrbit` /
  `ReducedOrbit.Piecewise` fit/evaluation/drift against Astropy/scipy.

### Changed

- `Sidereon.GNSS.Constellation.to_csv/2` gains a `:booleans` option: `:lower`
  (default, conventional `true`/`false`) or `:title` (`True`/`False`, for a
  pandas-style consumer that reads the `active` column as Python booleans).
- `Sidereon.GNSS.QC.chi2_inv/2` now inverts the regularized-gamma chi-square CDF
  and is checked against `scipy.stats.chi2.ppf`, replacing the older
  Wilson-Hilferty approximation.

## [0.9.0] - 2026-06-05

A large GNSS expansion - signal generation, measurement modelling, velocity,
quality control, and differential positioning - alongside a consolidation of
the whole GNSS surface under the `Sidereon.GNSS.*` namespace.

### Added

- **`Sidereon.GNSS.Signal.CA`** - GPS L1 C/A Gold-code generation, chip indexing,
  and auto/cross-correlation (IS-GPS-200 G1/G2 generators and per-PRN taps).
- **`Sidereon.GNSS.Signal.Correlator`** - C/A code+carrier replica, coherent
  correlation, a 2-D code-phase/Doppler acquisition search, and the
  coherent-integration (sinc²) loss model.
- **`Sidereon.GNSS.Navigation.LNAV`** - GPS LNAV subframe synthesis and decoding:
  TLM/HOW, time-of-week, subframe parity (IS-GPS-200 Table 20-XIV), and
  ephemeris bit-packing.
- **`Sidereon.GNSS.Observables`** - predicted geometric range, range-rate, Doppler,
  satellite clock, elevation, and azimuth from a receiver position and an SP3
  ephemeris, with light-time (transmit-time) and Sagnac corrections.
- **`Sidereon.GNSS.Geometry`** - satellite visibility above an elevation mask,
  dilution of precision (GDOP/PDOP/HDOP/VDOP/TDOP), DOP/visibility time series,
  and rise/set passes.
- **`Sidereon.GNSS.Velocity`** - receiver velocity and clock drift from Doppler or
  pseudorange-rate measurements by least squares over the line-of-sight geometry.
- **`Sidereon.GNSS.QC`** - measurement quality control: residual-based RAIM fault
  detection, leave-one-out fault detection and exclusion (FDE), and
  elevation/C-N₀ measurement weighting.
- **`Sidereon.GNSS.IonosphereFree`** - the dual-frequency ionosphere-free
  pseudorange combination, with standard per-system frequency pairs
  (GPS L1/L2, Galileo E1/E5a, BeiDou B1I/B3I).
- **`Sidereon.GNSS.DGNSS`** - code-differential positioning: base-station
  pseudorange corrections and corrected rover solves that cancel the errors
  common to both receivers (satellite clock, ephemeris, short-baseline
  atmosphere).
- **`Sidereon.GNSS.SolutionReport`** - a per-satellite and summary diagnostic over
  a position solution: elevation/azimuth, post-fit and RAIM-normalized
  residuals, DOP, residual RMS, and the integrity verdict.
- **`Sidereon.GNSS.ReducedOrbit.Piecewise`** - a piecewise (segmented)
  reduced-orbit model that tiles a span into contiguous fitted segments for
  tighter caching/transport accuracy than a single mean-element fit.

### Changed

- **Breaking:** GNSS modules now live under the `Sidereon.GNSS.*` namespace. The
  old top-level GNSS names (`Sidereon.SP3`, `Sidereon.PointPositioning`,
  `Sidereon.GnssData`, etc.) were removed instead of retained as aliases, matching
  the library's current single-client / pre-broad-adoption status. Examples:
  `Sidereon.GNSS.SP3`, `Sidereon.GNSS.Positioning`, `Sidereon.GNSS.Data`,
  `Sidereon.GNSS.RINEX.Observations`, `Sidereon.GNSS.ReducedOrbit`,
  `Sidereon.GNSS.Signal.CA`, and `Sidereon.GNSS.Navigation.LNAV`.
- Internal GNSS implementation helpers were consolidated under
  `Sidereon.GNSS.Core` for shared constants, ECEF input normalization,
  epoch/window handling, validation, source sampling, and versioned-map guards.
- Hardened public-API input validation across the GNSS modules: malformed
  receiver/base positions, out-of-range RAIM options, sub-second piecewise
  segment lengths, out-of-range LNAV flags, and duplicate observations now
  return tagged errors (or raise a clear `ArgumentError` for invalid options)
  instead of crashing, looping, or silently truncating.

## [0.8.0] - 2026-06-05

Observation parsing and a compact orbit model. Sidereon can now read a station's
RINEX observation file end-to-end into pseudoranges, and distill a position
track into a tiny, transportable mean-element model.

### Added

- **`Sidereon.GNSS.RINEX.Observations`** - RINEX 3 observation parsing with Hatanaka (CRINEX 1.0
  and 3.0) decoding. Decodes `.crx`/`.rnx`, exposes the header (incl. the
  surveyed `APPROX POSITION`), observation codes, and epochs, and extracts
  single-frequency pseudoranges (`pseudoranges/3`) in the
  `[{satellite_id, range_m}]` shape `Sidereon.GNSS.Positioning.solve/4` consumes -
  closing the loop from a station's observation file to a recovered position.
  `Sidereon.GNSS.Data` gains a station observation product fetch and an
  `observations/2` loader. CRINEX decoding is verified byte-for-byte against
  `crx2rnx`; an end-to-end test recovers a surveyed station position to metre
  level from real GPS observations.

- **`Sidereon.GNSS.ReducedOrbit`** - a compact, fitted mean-element approximation of an
  orbit for caching, transport, and quick visibility math (not orbit
  determination). Fits from an `Sidereon.GNSS.SP3` track or a list of ECEF samples;
  evaluates position/velocity (ECEF by default, GCRS on request); reports a
  source-backed `drift/3` against the source ephemeris; and serialises to a
  stable, versioned map (`to_map/1`/`from_map/1`). Two models: `:circular_secular`
  (default) and `:eccentric_secular` (nonsingular `h = e·sin ω`, `k = e·cos ω`),
  the latter recovering the radial `a·e` signal that the circular model discards -
  cutting full-day extrapolation error by one-to-three orders of magnitude for
  GPS and BeiDou while matching the circular model on near-circular Galileo.

## [0.7.0] - 2026-06-04

GNSS positioning. Sidereon can now recover a receiver position from pseudoranges
against precise or broadcast ephemeris, with the supporting ephemeris,
correction, time, and data-fetch layers.

### Added

- **`Sidereon.GNSS.Positioning`** - single-point positioning (SPP). Solves a
  receiver position, clock, and geometry diagnostics from one epoch of
  pseudoranges against either an `Sidereon.GNSS.SP3` precise product or an
  `Sidereon.GNSS.Broadcast` handle. Multi-constellation
  (GPS / Galileo / BeiDou / GLONASS) solves carry one receiver clock per system;
  the solution reports position, geodetic position, per-system clocks, DOP,
  residuals, used/rejected satellites, and solver metadata.
- **`Sidereon.GNSS.SP3`** - SP3-c/SP3-d precise orbit/clock loading and arbitrary-epoch
  satellite position/clock interpolation, plus `satellite_ids/1` to read the
  product's declared satellite set.
- **`Sidereon.GNSS.Constellation`** - a GPS constellation catalog built from
  CelesTrak `gps-ops` OMM identity and an optional NAVCEN status/SVN overlay
  (PRN ↔ SVN ↔ NORAD ↔ SP3 id, active/usable flags). Merges sources only when
  the block type matches, recording PRN-transition disagreements as conflicts
  rather than corrupting identity; exports the compact mapping CSV and validates
  a catalog (duplicate PRNs/NORAD ids, inactive/unusable PRNs, and missing/extra
  satellites against a loaded `Sidereon.GNSS.SP3` product).
- **`Sidereon.GNSS.Broadcast`** - RINEX 3.x and 4.xx navigation parsing and
  broadcast orbit/clock evaluation: GPS LNAV, Galileo I/NAV and F/NAV, BeiDou
  D1/D2 (including geostationary satellites), and GLONASS (PZ-90.11 state-vector
  propagation by Runge–Kutta integration).
- **`Sidereon.GNSS.Ionosphere`** (broadcast Klobuchar, frequency-aware across L1/E1/B1I)
  and **`Sidereon.GNSS.Troposphere`** (Saastamoinen zenith delay + Niell mapping)
  correction models.
- **`Sidereon.GNSS.Data`** - an optional product fetch/cache layer: a catalog over
  public archives, HTTPS (`Req`) and FTP downloads, an atomic on-disk cache with
  SHA-256 integrity and provenance sidecars, a gzip-bomb guard, and an offline
  mode. Includes convenience loaders that return `Sidereon.GNSS.SP3` /
  `Sidereon.GNSS.Broadcast` handles. `Req` is an optional dependency.
- **`Sidereon.GNSS.Time`** - GNSS epoch/seconds-of-week and day-of-year helpers.

### Notes

- The GNSS numerical core lives in the Rust `astrodynamics` / `astrodynamics-gnss`
  crate layer. Its libm-bound components (orbit and clock evaluation, ionosphere,
  troposphere, dilution of precision) are held to bit-exact (0 ULP) parity
  against pinned Python references; broadcast orbits are additionally validated
  against precise SP3 products. The least-squares solver's final position is a
  sub-micron solver-agreement result, not a 0-ULP claim.

---

Releases before 0.7.0 predate this changelog.

[Unreleased]: https://github.com/neilberkman/sidereon-ex/compare/v4.4.0...HEAD
[4.4.0]: https://github.com/neilberkman/sidereon-ex/compare/v4.3.0...v4.4.0
[3.0.0]: https://github.com/neilberkman/sidereon-ex/compare/v2.1.1...v3.0.0

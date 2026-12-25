# Third-Party Notices

sidereon is licensed under the MIT License (see `LICENSE`). It contains, ports,
or derives code and data from the following third-party sources. Their required
attributions, notices, and applicable license terms (including the IERS
Conventions Software License and the NAIF Rules Regarding Use of SPICE) are
reproduced below and in `LICENSES/`. No copyleft (GPL/LGPL/AGPL/MPL/EUPL/CDDL)
code or dependencies are included.

--------------------------------------------------------------------------------
## Orekit 13.1.10 and Hipparchus 4.0.3 (Apache License 2.0)

The IERS 2010 Earth-orientation module in `sidereon-core` includes Orekit
13.1.10's IERS coefficient tables and fundamental nutation arguments. Its date,
rotation, and interpolation code includes adaptations of the following
Apache-2.0 sources:

- `AbsoluteDate.java`, `DateComponents.java`, `TimeComponents.java`,
  `UTCScale.java`, `UTCTAIOffset.java`, `UT1Scale.java`, `CIRFProvider.java`,
  `TIRFProvider.java`, `ITRFProvider.java`, `Transform.java`,
  `EOPHistory.java`, `IERSConventions.java`, `FundamentalNutationArguments.java`,
  `NutationCodec.java`, `PoissonSeries.java`, `PoissonSeriesParser.java`,
  `PolynomialParser.java`, `PolynomialNutation.java`, `SeriesTerm.java`,
  `TideTerm.java`, `LuniSolarTerm.java`, `PlanetaryTerm.java`,
  `GeneralTerm.java`, and `NoFarPlanetsTerm.java`. Copyright 2002-2025 CS GROUP.
- `TimeOffset.java`. Copyright 2022-2025 Luc Maisonobe.
- `KinematicTransform.java`. Copyright 2022-2025 Romain Serra.
- `Rotation.java`, `Vector3D.java`, `HermiteInterpolator.java`, `FastMath.java`,
  and `MathArrays.java`. Licensed to the Apache Software Foundation (ASF)
  under one or more contributor license agreements. Their headers refer to the
  Hipparchus NOTICE for copyright ownership and identify the modifications by
  the Hipparchus project.

The JPL DE binary ephemeris reader includes adaptations of these Orekit sources:

- `JPLEphemeridesLoader.java`, `PosVelChebyshev.java`, `JPLCelestialBody.java`,
  `Frame.java`, `TimeScale.java`, `TDBScale.java`, and `TCBScale.java`.
  Copyright 2002-2025 CS GROUP.
- `JPLInertialTransformProvider.java`. Copyright 2002-2026 CS Group.

The analytic zonal propagators use the Eckstein-Hechler and Brouwer-Lyddane
models and orbital element calculations from Orekit (Copyright 2002-2025
CS GROUP), with elementary functions and derivative arithmetic from Hipparchus
under the same Apache License.

The GNSS attitude module includes Orekit's `GNSSAttitudeContext`, turn
providers, and `TurnSpan` (Copyright 2002-2025 CS GROUP), and Hipparchus'
`BracketingNthOrderBrentSolver`, `UnivariateSolverUtils`,
`UnivariateDerivative2`, and `FieldVector3D` under the same license.

The conjunction module includes adaptations of Orekit's `DefaultEncounterLOF`,
`ShortTermEncounter2DDefinition`, `StateCovariance`, and `Alfano2005`, and
Hipparchus' symmetric eigensolver, error function, and FastMath tables under
the same license.

The DE440 test record (`test/fixtures/de/lnxp1990.440`, test fixture only, not
included in published packages) is from the NASA/JPL ephemeris distributed with
`orekit-data`.

The Apache License, Version 2.0 is distributed as `LICENSES/Apache-2.0.txt`,
and the upstream notices are distributed as `LICENSES/OREKIT-NOTICE.txt` and
`LICENSES/HIPPARCHUS-NOTICE.txt`.

--------------------------------------------------------------------------------
## RTKLIB (BSD 2-Clause)

The integer least-squares (MLAMBDA/LAMBDA) routine is a Rust port of RTKLIB's
`lambda.c`. The broadcast ephemeris evaluators follow RTKLIB's `ephemeris.c`
(`eph2pos`, `eph2clk`, `geph2pos`, `geph2clk`, `seph2pos`, `deq`, `glorbit`)
and its ephemeris selection (`seleph`, `selgeph`, `selseph`, `satexclude`,
`uniqnav`). The PPP measurement update, RTKLIB geometry, precise ephemeris,
single-frequency SPP, and HARDISP evaluations follow the corresponding RTKLIB
equations and tables. The complete license text is distributed as
`LICENSES/RTKLIB-LICENSE.txt`.

  Copyright (c) 2007-2020, T. Takasu, All rights reserved.

  Redistribution and use in source and binary forms, with or without
  modification, are permitted provided that the following conditions are met:

  1. Redistributions of source code must retain the above copyright notice,
     this list of conditions and the following disclaimer.
  2. Redistributions in binary form must reproduce the above copyright notice,
     this list of conditions and the following disclaimer in the documentation
     and/or other materials provided with the distribution.

  THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
  AND ANY EXPRESS OR IMPLIED WARRANTIES ARE DISCLAIMED. IN NO EVENT SHALL THE
  COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT,
  INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES ARISING IN ANY WAY
  OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH
  DAMAGE.

--------------------------------------------------------------------------------
## ERFA (BSD 3-Clause)

Nutation and precession coefficient tables and conventions in `sidereon-core`
are derived from ERFA (Essential Routines for Fundamental Astronomy), itself
derived from IAU SOFA.

  Copyright (C) 2013-2023, NumFOCUS Foundation. All rights reserved.
  Licensed under the BSD 3-Clause License.

The complete BSD 3-Clause license, including ERFA's SOFA-heritage terms, is
distributed as `LICENSES/ERFA-BSD-3-Clause.txt`.

--------------------------------------------------------------------------------
## SciPy (BSD 3-Clause), Cephes, and Boost Math (BSL-1.0)

The trust-region least-squares solver (`trust-region-least-squares`) contains
Rust ports of corresponding SciPy least-squares routines. The Cephes
inverse-gamma and normal functions and Brent's root solver in `sidereon-core`
are covered by the SciPy license (`LICENSES/SciPy-BSD-3-Clause.txt`). Cephes
Math Library copyright 1984-1995 Stephen L. Moshier. The inverse-gamma seed and
Lanczos coefficients include Boost Math material copyright John Maddock 2006,
under the Boost Software License, Version 1.0 (`LICENSES/BOOST-LICENSE.txt`).
Brent's solver is credited to Charles Harris.

  Copyright (c) 2001-2002 Enthought, Inc. 2003, SciPy Developers.
  All rights reserved.
  Licensed under the BSD 3-Clause License.

--------------------------------------------------------------------------------
## IERS Conventions Software

The solid-earth, ocean, pole, and zonal Earth tide implementations in
`sidereon-core` derive from the IERS Conventions reference routines
(`DEHANTTIDEINEL.F`, official source accessed 2026-07-20 at
https://iers-conventions.obspm.fr/content/chapter7/software/dehanttideinel/DEHANTTIDEINEL.F;
`ARG2.F`; `HARDISP.F`, via RTKLIB `tides.c`; `DEHANTTIDEINEL.F`, via RTKLIB
demo5 `tides.c`; and Chapter 8 `RG_ZONT2.F` rev. 2011-12-20 and `FUNDARG.F`
rev. 2010-02-25), used under the IERS Conventions Software License (not a
general permissive license; its conditions apply).

The renamed Rust routines, IERS acknowledgments, and derived-work descriptions
from
[sidereon-core 4.10.0](https://github.com/neilberkman/sidereon/tree/v4.10.0/crates/sidereon-core/src)
are distributed under
`third_party_source/sidereon-core/`:

- `third_party_source/sidereon-core/tides/mod.rs` (`DEHANTTIDEINEL.F`)
- `third_party_source/sidereon-core/tides/ocean.rs` (`ARG2.F`)
- `third_party_source/sidereon-core/tides/ocean_rtklib.rs` (`HARDISP.F`)
- `third_party_source/sidereon-core/rtk_filter/relpos_tide.rs` (`DEHANTTIDEINEL.F`)
- `third_party_source/sidereon-core/igs_erp/zonal_tides.rs` (`RG_ZONT2.F`, `FUNDARG.F`)

The intact license notice is reproduced in
`LICENSES/IERS-CONVENTIONS-SOFTWARE-LICENSE.txt`. This Sidereon derived work is
neither distributed by nor endorsed by the IERS Conventions Center. Published
results obtained with these routines should acknowledge use of the IERS
Conventions software.

--------------------------------------------------------------------------------
## Reference BLAS and LAPACK 3.12.1 (Modified BSD 3-Clause)

`trust-region-least-squares` (`src/netlib.rs`) ports the Reference BLAS and
LAPACK 3.12.1 thin-SVD (`DGESDD`) and BLAS routines, and `sidereon-core`
(`src/astro/math/netlib.rs`, `lstsq.rs`, and `small_matrix.rs`) ports
unblocked Householder QR (`DGEQR2`, `DLARFG`, `DLARF1F`), small-system
least squares (`DGELSD` / `DLALSD`), and small-matrix linear solve, inverse,
and 2x2 symmetric eigensolver routines (`DGESV`, `DGETRF2`, `DGETRS`, `DLASWP`,
`DTRSM`, `DLAEV2`). The complete license text is distributed as
`LICENSES/NETLIB-LICENSE.txt`.

  Copyright (c) 1992-2025 The University of Tennessee and The University
                          of Tennessee Research Foundation.  All rights
                          reserved.
  Copyright (c) 2000-2025 The University of California Berkeley. All
                          rights reserved.
  Copyright (c) 2006-2025 The University of Colorado Denver.  All rights
                          reserved.
  Licensed under the Modified BSD 3-Clause License.

--------------------------------------------------------------------------------
## GeographicLib 2.2 (MIT)

`sidereon-core` (`src/geodesic.rs` and `src/geodesic/polygon.rs`) ports the
ellipsoid geodesic series, starting guesses, inverse solver, and `PolygonArea`
of GeographicLib 2.2's `geodesic.c`. The full license text is distributed as
`LICENSES/GEOGRAPHICLIB-LICENSE.txt`.

  Copyright (c) 2012-2025, Charles Karney.
  Licensed under the MIT License.

--------------------------------------------------------------------------------
## NAIF CSPICE N0067 (NASA/JPL SPICE Rules)

`sidereon-core` (`src/astro/spk.rs`, `src/astro/spk/`, and
`src/astro/body_frames/`) follows the algorithms, arithmetic order, and
constants of NAIF CSPICE N0067 (SPK/DAF segment lookup and evaluators, NAIF
inertial frames, IAU WGCCRE 2015 / `pck00011.tpc` orientation models, binary
PCK types 2, 3, and 20, lunar PA/ME frames, ellipsoid and surface geometry, and
SPICELIB rotation/vector helpers).

SPICE is implemented and maintained by the California Institute of Technology /
Jet Propulsion Laboratory (JPL) under contract to NASA and sponsored by NASA's
Planetary Science Division. Per the NAIF Rules Regarding Use of SPICE
(https://naif.jpl.nasa.gov/naif/rules.html, JPL Clearance CL#05-2438): SPICE
components are publicly available without fee or licensing for non-commercial
and commercial use (TSPA export designation); redistribution of the unmodified
SPICE Toolkit requires prior written clearance from the NAIF manager, while
derived third-party SPICE-based software is permitted without NAIF support;
modifications must be noted; and acknowledgement of NASA's SPICE system is
encouraged. This Sidereon implementation is not supported or endorsed by NAIF,
JPL, Caltech, or NASA.

  THIS SOFTWARE AND ANY RELATED MATERIALS WERE CREATED BY THE CALIFORNIA
  INSTITUTE OF TECHNOLOGY (CALTECH) UNDER A U.S. GOVERNMENT CONTRACT WITH THE
  NATIONAL AERONAUTICS AND SPACE ADMINISTRATION (NASA). THE SOFTWARE IS
  TECHNOLOGY AND SOFTWARE PUBLICLY AVAILABLE UNDER U.S. EXPORT LAWS AND IS
  PROVIDED "AS-IS" TO THE RECIPIENT WITHOUT WARRANTY OF ANY KIND, INCLUDING ANY
  WARRANTIES OF PERFORMANCE OR MERCHANTABILITY OR FITNESS FOR A PARTICULAR USE
  OR PURPOSE (AS SET FORTH IN UNITED STATES UCC§2312-§2313) OR FOR ANY PURPOSE
  WHATSOEVER, FOR THE SOFTWARE AND RELATED MATERIALS, HOWEVER USED.

  IN NO EVENT SHALL CALTECH, ITS JET PROPULSION LABORATORY, OR NASA BE LIABLE
  FOR ANY DAMAGES AND/OR COSTS, INCLUDING, BUT NOT LIMITED TO, INCIDENTAL OR
  CONSEQUENTIAL DAMAGES OF ANY KIND, INCLUDING ECONOMIC DAMAGE OR INJURY TO
  PROPERTY AND LOST PROFITS, REGARDLESS OF WHETHER CALTECH, JPL, OR NASA BE
  ADVISED, HAVE REASON TO KNOW, OR, IN FACT, SHALL KNOW OF THE POSSIBILITY.

  RECIPIENT BEARS ALL RISK RELATING TO QUALITY AND PERFORMANCE OF THE SOFTWARE
  AND ANY RELATED MATERIALS, AND AGREES TO INDEMNIFY CALTECH AND NASA FOR ALL
  THIRD-PARTY CLAIMS RESULTING FROM THE ACTIONS OF RECIPIENT IN THE USE OF THE
  SOFTWARE

--------------------------------------------------------------------------------
## f2c / libf2c (AT&T / Lucent Technologies / Bellcore Permission Notice)

`sidereon-core` (`src/astro/body_frames/spice_math.rs` (`d_mod`, `pow_di`) and
`src/astro/spk/propagation.rs` (`d_mod`)) ports the corresponding `f2c` /
`libf2c` Fortran runtime helpers used by CSPICE.

  Copyright 1990 - 1997 by AT&T, Lucent Technologies and Bellcore.

  Permission to use, copy, modify, and distribute this software
  and its documentation for any purpose and without fee is hereby
  granted, provided that the above copyright notice appear in all
  copies and that both that the copyright notice and this
  permission notice and warranty disclaimer appear in supporting
  documentation, and that the names of AT&T, Bell Laboratories,
  Lucent or Bellcore or any of their entities not be used in
  advertising or publicity pertaining to distribution of the
  software without specific, written prior permission.

  AT&T, Lucent and Bellcore disclaim all warranties with regard to
  this software, including all implied warranties of
  merchantability and fitness.  In no event shall AT&T, Lucent or
  Bellcore be liable for any special, indirect or consequential
  damages or any damages whatsoever resulting from loss of use,
  data or profits, whether in an action of contract, negligence or
  other tortious action, arising out of or in connection with the
  use or performance of this software.

--------------------------------------------------------------------------------
## python-sgp4 (MIT) and Vallado / CelesTrak SGP4

`sidereon-core` (`src/astro/sgp4/` and `src/astro/tle.rs`) ports David
Vallado's SGP4 C++ reference implementation distributed through CelesTrak and
wrapped by `python-sgp4` (https://github.com/brandon-rhodes/python-sgp4).

Reference citation requested by `python-sgp4` and CelesTrak:

  Vallado, David A., Paul Crawford, Richard Hujsak, and T.S. Kelso,
  "Revisiting Spacetrack Report #3," presented at the AIAA/AAS
  Astrodynamics Specialist Conference, Keystone, CO, 2006 August 21-24,
  AIAA 2006-6753 (https://celestrak.org/publications/AIAA/2006-6753/,
  https://celestrak.org/software/vallado-sw.php).

  The MIT License (MIT)
  Copyright © 2012-2016 Brandon Rhodes

  Permission is hereby granted, free of charge, to any person obtaining a copy
  of this software and associated documentation files (the "Software"), to deal
  in the Software without restriction, including without limitation the rights
  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
  copies of the Software, and to permit persons to whom the Software is
  furnished to do so, subject to the following conditions:

  The above copyright notice and this permission notice shall be included in
  all copies or substantial portions of the Software.

  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
  SOFTWARE.

--------------------------------------------------------------------------------
## FDLIBM (Sun Microsystems Permission Notice)

`sidereon-core` (`src/astro/math/fdlibm.rs`) ports the FDLIBM sine, cosine, and
binary64 Payne-Hanek argument-reduction routines (`e_rem_pio2`, `k_rem_pio2`,
`k_sin`, `k_cos`).

  Copyright (C) 1993 by Sun Microsystems, Inc. All rights reserved.

  Developed at SunSoft, a Sun Microsystems, Inc. business.
  Permission to use, copy, modify, and distribute this
  software is freely granted, provided that this notice
  is preserved.

--------------------------------------------------------------------------------
## newtua-lzw-z (MIT)

The bounded historical Unix `compress` (`.Z`) decoder in
`native/sidereon_nif/src/unix_compress.rs` is derived from the `newtua-lzw-z`
0.1.0 decoder core, modified to stop before an output-byte limit would be
exceeded. This derived code is used under the MIT license option:

  MIT License

  Copyright (c) 2026 Aleksei Trankov

  Permission is hereby granted, free of charge, to any person obtaining a copy
  of this software and associated documentation files (the "Software"), to deal
  in the Software without restriction, including without limitation the rights
  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
  copies of the Software, and to permit persons to whom the Software is
  furnished to do so, subject to the following conditions:

  The above copyright notice and this permission notice shall be included in
  all copies or substantial portions of the Software.

  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
  SOFTWARE.

--------------------------------------------------------------------------------
## Compiled Rust dependencies (Apache-2.0 and ISC)

The source-build and precompiled NIF distributions include the following locked
Rust dependencies:

- approx 0.5.1 — Apache-2.0; Copyright 2015 Brendan Zabarauskas.
- nalgebra 0.33.3 — Apache-2.0; Copyright 2020 Sébastien Crozet.
- nalgebra-macros 0.2.2 — Apache-2.0; authors Andreas Longva and Sébastien
  Crozet.
- simba 0.9.1 — Apache-2.0; author Sébastien Crozet.
- libloading 0.8.9 and 0.9.1 — ISC; Copyright © 2015 Simonas Kazlauskas.

The full Apache License 2.0 is distributed as `LICENSES/Apache-2.0.txt`. The
complete libloading ISC copyright and permission notice is distributed as
`LICENSES/ISC-libloading.txt`.

--------------------------------------------------------------------------------
## Reference specifications and embedded data (no source code copied)

The following informed implementations from public specifications and
literature, or supply embedded public data tables in `sidereon-core`; no source
code was copied:

- Frame and time-scale conventions cross-checked against Skyfield (MIT) and the
  IAU conventions.
- Galileo NeQuick-G: implemented from European Commission, "European GNSS
  (Galileo) Open Service: Ionospheric Correction Algorithm for Galileo Single
  Frequency Users", Issue 1.2, September 2016
  (https://www.gsc-europa.eu/sites/default/files/sites/all/files/Galileo_Ionospheric_Model.pdf).
  The embedded MODIP (`modipNeQG_wrapped.txt`) and monthly CCIR
  (`ccir11.txt`-`ccir22.txt`) tables in `src/ionex/nequick_g_data.rs` were
  converted from the document's Annex C text files to Rust arrays. Source
  acknowledgement per European GNSS Service Centre Terms of Use
  (https://www.gsc-europa.eu/terms-of-use#copyright, authorising downloading,
  reproduction and use of all materials and documents published on the Website
  with source acknowledgement): © EU 2011-2026. Document copyright
  © European Commission, 2016, subject to the document's Terms of Use and
  Disclaimers (p. i).
- NRLMSISE-00: U.S. Naval Research Laboratory (public domain).
- EGM96 geoid undulation grid (`src/egm96_geoid_1deg.bin`): Earth Gravitational
  Model 1996, a joint NIMA (now NGA) / NASA GSFC / Ohio State University model.
  As a work of the U.S. Government it is in the public domain and is
  distributed by NGA without restriction. The embedded file is the official
  15-arcminute grid (`WW15MGH.DAC`) decimated to a 1-degree lattice; each
  sample is a genuine EGM96 undulation value at the corresponding node.
- Regional geoid test windows under `test/fixtures/geoid/` (test fixtures only,
  not included in published packages):
  - `geoid18_prvi_window_le.bin`, `geoid18_prvi_window_be.bin`,
    `geoid18_prvi_window.gtx`, `geoid12b_alaska_antimeridian_le.bin`, and
    `geoid12b_alaska_antimeridian.gtx`: small windows cut from NOAA National
    Geodetic Survey GEOID18 (`g2018p0`) and GEOID12B (`g2012ba1` /
    `g2012a_alaska`) files. Works of the U.S. Government in the public domain
    (17 U.S.C. 105).
  - `raf18_greenwich_window.gtx`: small window cut from IGN France `RAF18.gtx`
    (via OSGeo `proj-datumgrid`), distributed under the Etalab Licence Ouverte
    v2.0.
  - `nrcan_ht2_nodata_window.gtx`: small window cut from Natural Resources
    Canada `HT2_2010v70.gtx` (via OSGeo `proj-datumgrid`), distributed under
    the Open Government Licence - Canada.
  - `colfftwg2020_dms_window.isg`: small window cut from V.N. Grigoriadis and
    G.S. Vergos (2020), `ColFFTWG2020`, GFZ Data Services / ISG
    (`doi:10.5880/isg.2020.003`), licensed under CC BY 4.0.
  - `qgeoidcol2023_deg_window.isg`: small window cut from Q. Liu, M. Schmidt,
    L. Sánchez, L. Moisés, and D. Cortez (2023), `QGeoidCOL2023`, GFZ Data
    Services / ISG (`doi:10.5880/isg.2023.007`), licensed under CC BY 4.0.

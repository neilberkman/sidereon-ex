# SP3 test-fixture provenance

## `GRG0MGXFIN_20201760000_01D_15M_ORB.SP3`

IGS MGEX final combined precise orbit + clock product (CNES/CLS/GRGS), 2020
day-of-year 176, 15-minute grid, GPS time, carrying GPS / GLONASS / Galileo (no
BeiDou). Redistributed public IGS product. Used by the SP3 interpolation and
reduced-orbit tests.

## `made_up_day_20201770000_01D_05M.sp3`

Not a product of an analysis center. Each orbit is one numerically integrated arc over
2020-06-25 (gravity field, Sun, Moon, solid tide, relativity and five radiation terms),
whose initial state and radiation terms are fitted to positions near the truth. A copy of
the file of the same name in the `sidereon-core` fixtures, whose repository has the
generator (`fixtures-generators/sp3_made_up_day/made_up_day.py`).

- **Sources of the fits:** for GPS the IGS final combinations `igs21114.sp3` and
  `igs21115.sp3` with the clocks of `igs21114.clk` less the straight line that separates
  their time scale from broadcast GPS time; for the other systems the orbits and clocks of
  the broadcast file `BRDC00WRD_R_20201770000_01D_MN.rnx`; Earth rotation from
  `igs21117.erp`. All are in `https://igs.bkg.bund.de/root_ftp/IGS`.
- **Content:** 289 epochs at 5-minute spacing, 2020-06-25 00:00 through 2020-06-26 00:00
  GPST; 90 satellites across GPS, GLONASS, Galileo, BeiDou and QZSS. The last epoch has no
  clocks. The accuracy exponents are 7 for GPS and 10 for the other systems.
- **sha256** (1597234 bytes):
  `3c8c5b58251e0b69a79a42b29672a4f3512569f2d71a33eddb8a6af74066307c`

`made_up_day_trims.py` writes the shorter files from it. Their records are unchanged and
the header still lists all satellites.

| File | Epochs | Satellites | sha256 |
|---|---|---|---|
| `made_up_day_20201770000_02H_05M.sp3` | 24, 00:00 through 01:55 | all | `043a8f8c0e6aecba73bcc25b89235328e0517abbde36c3e0d9200279173155bc` |
| `made_up_day_20201770000_06H_05M.sp3` | 73, 00:00 through 06:00 | all | `c23c1ec38cf563ac061527f185da0df52b86509065da8a7113df217e052851af` |
| `made_up_day_20201770000_01D_05M_C08_C14.sp3` | 288, 00:00 through 23:55 | C08 (IGSO), C14 (MEO) | `3a93405e1cc9850adeee798bc6a905773742244fa523337cfa407975fb52c1ad` |
| `made_up_day_20201770000_10M_05M_C08_C14.sp3` | 2, 00:00 and 00:05 | C08, C14 | `aeb8caefd3662439d50faf85aaf5faad20aeb53e833b8b2085662e90c9e74d36` |

## `degenerate_coincident_5sat.sp3`

Hand-authored rank-deficient fixture, not a redistributed product: five GPS
satellites placed at one ECEF point at eleven 15-minute epochs, 00:00 through
02:30 GPST on 2020-06-24, for the graceful-degeneracy path. Eleven is the node
count the position interpolator takes (RTKLIB pephpos's `NMAX + 1`), so every
epoch is served. Byte-identical to the core crate's fixture of the same name.

## `IGS0OPSFIN_20261200945_02H30M_15M_ORB.SP3`

- **Source:** BKG IGS final products for GPS week 2416,
  `https://igs.bkg.bund.de/root_ftp/IGS/products/2416/IGS0OPSFIN_20261200000_01D_15M_ORB.SP3.gz`.
- **Product:** IGS final GPS precise orbit product for 2026 day-of-year 120,
  15-minute grid, GPS time. Used by the C+D Phase 1 PASA/SCOA RTKLIB oracle.
- **Raw sha256** (`.gz`, as fetched):
  `c06164f34b3e8fbbebe63d0619475c32fce4ce42e40254a9dbc531afb922a802`.
- **Trim:** decompressed the daily SP3, preserved the header, retained epochs
  from 09:45:00 through 12:15:00 GPST (11 SP3 epochs), then appended `EOF`.
  This gives the 10:00-12:00 observation arc one 15-minute interpolation margin
  at each side.
- **sha256** (committed `.SP3`, 29319 bytes):
  `8d3896583b8d2662d3012485c5c92f52a72124ccf199eb24760464411f968d6b`.
- **Rebuild recipe:**
  `test/fixtures/rtk/generators/cd_phase1_pasa_scoa_2026_120.py`.

## `store_v2/`

- **`g01_quadratic_clock.sp3`:** hand-authored SP3-c product, not a
  redistributed one. G01 has eleven records at 15-minute epochs, 00:00 through
  02:30 GPST on 2020-06-24. Positions move 100 km per epoch on each axis.
  Clocks are 123.456789 + 0.5 i^2 microseconds at epoch i, so cubic and linear
  clock interpolation differ between nodes.
- **`g01_quadratic_clock_v2.store`:** the version 2 precise-interpolant store
  that sidereon 4.3.0 (`sidereon-core` 4.3.0) writes for that product with
  `Interpolant.artifact_bytes/2`.
- **`g01_quadratic_clock_v2.json`:** the G01 states that sidereon 4.3.0 reads
  back from the store, with the writer versions and the sha256 of both inputs.
- **Generator:** `store_v2/generate.exs`, run from a sidereon v4.3.0 source
  tree with Elixir 1.19.4 on OTP 28 and the NIF built from source:
  `SIDEREON_BUILD=1 MIX_ENV=test mix run <this tree>/test/fixtures/sp3/store_v2/generate.exs <this tree>/test/fixtures/sp3/store_v2/g01_quadratic_clock.sp3 <output dir>`.
- **sha256:**
  - `g01_quadratic_clock.sp3`:
    `99bc4a2900310bfd34ab087b527545465a7af50de4d99f6f1ba565c8db560171`
  - `g01_quadratic_clock_v2.store` (5888 bytes):
    `ee52efb6c189d370e46b2550c7027f16f4c2916b6772b71453d984a1312e0b51`
- **Use:** `sp3_store_v2_test.exs`, which pins how 4.4.0 reads version 2 stores.

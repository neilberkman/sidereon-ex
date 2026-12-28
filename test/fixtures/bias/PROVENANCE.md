# Code bias files

Every number in these files is made up: a formula of the satellite, the signal and the
station. They are copies of the files of the same names in the `sidereon-core` fixtures,
whose repository has the generator (`fixtures-generators/code_bias/made_up.py`).

| File | Content | sha256 |
|---|---|---|
| `made_up_osb_202606.bia.gz` | Absolute code biases of GPS, GLONASS and Galileo satellites for June 2026 in Bias-SINEX 1.00, compressed with `gzip -n -9`. One line holds a byte that is not UTF-8 | `122cf0ac284bc62fae449b7136adb73cecf82dafdbd2f877f46b18e490ca9b93` |
| `made_up_p1c1_202606.dcb` | P1-C1 code biases of satellites and receivers for June 2026 in the layout of the monthly files of CODE | `138e5ca2c62fa9e173b3f8b9aaa9799e5147e57e0c56fe5e909f370d53232b35` |

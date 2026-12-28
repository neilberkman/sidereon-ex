defmodule Sidereon.GNSS.RINEX.NavFile.IonoRow do
  @moduledoc """
  One ionosphere coefficient record of a navigation header: RINEX 3 `IONOSPHERIC CORR`, or
  RINEX 2 `ION ALPHA` (`"GPSA"`) and `ION BETA` (`"GPSB"`).

  `label` is the correction type (`"GPSA"`, `"GPSB"`, `"GAL"`, `"QZSA"`, `"QZSB"`, `"BDSA"`,
  `"BDSB"`, `"IRNA"`, `"IRNB"`), `values` the four coefficients, `nil` where one is blank.
  `time_mark` and `satellite` are the transmission time mark and the satellite of RINEX 3.04.
  """

  @enforce_keys [:label, :values]
  defstruct [:label, :values, time_mark: nil, satellite: nil]

  @type t :: %__MODULE__{
          label: String.t(),
          values: [float() | nil],
          time_mark: String.t() | nil,
          satellite: String.t() | nil
        }
end

defmodule Sidereon.GNSS.RINEX.NavFile.TimeSystemCorrection do
  @moduledoc """
  One time system correction of a navigation header: RINEX 3 `TIME SYSTEM CORR`, or RINEX 2
  `DELTA-UTC: A0,A1,T,W` (`"GPUT"`).

  `a0_s` and `a1_s_s` are the polynomial about `reference_time_s`, seconds of week
  `reference_week`. `source` and `utc_id` name the source of the parameters and the UTC they
  refer to. A blank field is `nil`.
  """

  @enforce_keys [:code, :a0_s]
  defstruct [
    :code,
    :a0_s,
    a1_s_s: nil,
    reference_time_s: nil,
    reference_week: nil,
    source: nil,
    utc_id: nil
  ]

  @type t :: %__MODULE__{
          code: String.t(),
          a0_s: float(),
          a1_s_s: float() | nil,
          reference_time_s: float() | nil,
          reference_week: float() | nil,
          source: String.t() | nil,
          utc_id: String.t() | nil
        }
end

defmodule Sidereon.GNSS.RINEX.NavFile.Header do
  @moduledoc """
  The header of a RINEX navigation file.

    * `version` - `{major, minor}`, such as `{3, 4}` or `{4, 2}`.
    * `file_type` - column 21: `"N"` for navigation data; RINEX 2 `"G"` (GLONASS) and `"H"`
      (SBAS).
    * `satellite_system` - column 41, `"M"` for a mixed file, `nil` where it is blank.
    * `program_run_by_date` - `%{program: _, run_by: _, date: _}` of `PGM / RUN BY / DATE`.
    * `comments` - the `COMMENT` texts, in order.
    * `iono_rows` - every ionosphere coefficient record, in order, as
      `Sidereon.GNSS.RINEX.NavFile.IonoRow`.
    * `iono` - the coefficient sets the rows form, sets of zeros included. State rows with
      `Sidereon.GNSS.RINEX.NavFile.set_iono_rows/2`, which changes both: the writer refuses
      rows that do not form the sets of `iono`. Without rows it writes those of the sets.
    * `time_system_corrections` - the time system correction records, in order, as
      `Sidereon.GNSS.RINEX.NavFile.TimeSystemCorrection`.
    * `leap_seconds` - `Sidereon.GNSS.RINEX.Observations.LeapSeconds`.
    * `other_records` - every other record as its line, and records whose values cannot be
      read.
    * `text` - the header lines as read, `[]` for a header built in code. The writer gives
      them again while they still read as this header.

  An absent record is `nil` or an empty list. To leave a record out, set its field so.
  """

  alias Sidereon.GNSS.Broadcast.IonoCorrections
  alias Sidereon.GNSS.RINEX.NavFile.IonoRow
  alias Sidereon.GNSS.RINEX.NavFile.TimeSystemCorrection
  alias Sidereon.GNSS.RINEX.Observations.LeapSeconds

  @enforce_keys [:version]
  defstruct [
    :version,
    file_type: "N",
    satellite_system: "M",
    program_run_by_date: nil,
    comments: [],
    iono: %IonoCorrections{gps: nil, beidou: nil},
    iono_rows: [],
    time_system_corrections: [],
    leap_seconds: nil,
    other_records: [],
    text: []
  ]

  @type t :: %__MODULE__{
          version: {non_neg_integer(), non_neg_integer()},
          file_type: String.t(),
          satellite_system: String.t() | nil,
          program_run_by_date: %{program: String.t(), run_by: String.t(), date: String.t()} | nil,
          comments: [String.t()],
          iono: IonoCorrections.t(),
          iono_rows: [IonoRow.t()],
          time_system_corrections: [TimeSystemCorrection.t()],
          leap_seconds: LeapSeconds.t() | nil,
          other_records: [String.t()],
          text: [String.t()]
        }
end

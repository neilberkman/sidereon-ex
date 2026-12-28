defmodule Sidereon.GNSS.SP3.ClockRecord do
  @moduledoc """
  A record of an SP3 product with a clock and without a position.

  A file states such a record with a position of zeros. It is in none of the states of the
  product, and `Sidereon.GNSS.SP3.clock_record/3` gives it.

    * `:clock_s` - the offset of the satellite clock in seconds, and `:clock_us` the number of
      the file in microseconds.
    * `:clock_rate_s_s` - the rate in seconds per second, and `:clock_rate_raw` the number of
      the file in 1e-4 microseconds per second. `nil` where the file has none.
    * `:velocity_m_s` - the earth-fixed velocity in metres per second, or `nil`.
    * `:clock_event`, `:clock_predicted`, `:maneuver`, `:orbit_predicted` - the flags of the
      record.
  """

  @enforce_keys [:clock_s, :clock_us]
  defstruct [
    :clock_s,
    :clock_us,
    :velocity_m_s,
    :clock_rate_s_s,
    :clock_rate_raw,
    clock_event: false,
    clock_predicted: false,
    maneuver: false,
    orbit_predicted: false
  ]

  @type t :: %__MODULE__{
          clock_s: float(),
          clock_us: float(),
          velocity_m_s: {float(), float(), float()} | nil,
          clock_rate_s_s: float() | nil,
          clock_rate_raw: float() | nil,
          clock_event: boolean(),
          clock_predicted: boolean(),
          maneuver: boolean(),
          orbit_predicted: boolean()
        }
end

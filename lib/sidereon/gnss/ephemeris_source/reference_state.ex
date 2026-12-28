defmodule Sidereon.GNSS.EphemerisSource.ReferenceState do
  @moduledoc """
  The position of a satellite at one epoch, for
  `Sidereon.GNSS.EphemerisSource.compare_position_series/4`.

    * `:query_j2000_s` - the epoch in seconds since J2000 in the time scale of the source.
    * `:position_ecef_m` - the earth-fixed position `{x, y, z}` in metres.
    * `:clock_s` - the offset of the satellite clock in seconds, `nil` where it is not known.
  """

  @enforce_keys [:query_j2000_s, :position_ecef_m]
  defstruct [:query_j2000_s, :position_ecef_m, :clock_s]

  @type t :: %__MODULE__{
          query_j2000_s: number(),
          position_ecef_m: {number(), number(), number()},
          clock_s: number() | nil
        }
end

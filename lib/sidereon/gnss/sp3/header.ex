defmodule Sidereon.GNSS.SP3.Header do
  @moduledoc """
  The header of an SP3 product, as `Sidereon.GNSS.SP3.header/1` gives it.

    * `:version` - the version of the format, `:a` to `:d`.
    * `:data_type` - `:position`, or `:velocity` for a file with velocity records.
    * `:num_epochs` - the number of epochs that were read. The number stated in the file is
      `Sidereon.GNSS.SP3.declared_epoch_count/1`.
    * `:data_used`, `:file_type` - descriptors of the first lines, such as `"MIXED"` and
      `"G"`, `nil` where the columns are blank.
    * `:coordinate_system` - the label of the reference frame, such as `"IGS14"`.
    * `:orbit_type` - the label of the orbit, such as `"FIT"`.
    * `:agency` - the producer.
    * `:gnss_week`, `:seconds_of_week`, `:mjd`, `:mjd_fraction` - the first epoch.
    * `:epoch_interval_s` - the stated distance of the epochs in seconds. The distance the
      epochs have is in `Sidereon.GNSS.SP3.satellite_coverage/1`.
    * `:time_system` - the label of the file, such as `"GPS"` or `"IRN"`.
    * `:time_scale` - the time scale of the epochs, such as `"GPST"`. NavIC time has no scale
      of its own and is `"GPST"`.
    * `:pos_vel_base`, `:clock_rate_base` - the bases of the accuracy exponents of the
      records, `nil` where the columns are blank.
    * `:satellites` - the stated satellites.
    * `:satellite_accuracy_codes` - the accuracy exponent of each of them, in the same order.
  """

  @enforce_keys [
    :version,
    :data_type,
    :num_epochs,
    :data_used,
    :coordinate_system,
    :orbit_type,
    :agency,
    :gnss_week,
    :seconds_of_week,
    :epoch_interval_s,
    :mjd,
    :mjd_fraction,
    :file_type,
    :time_system,
    :time_scale,
    :pos_vel_base,
    :clock_rate_base,
    :satellites,
    :satellite_accuracy_codes
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          version: :a | :b | :c | :d,
          data_type: :position | :velocity,
          num_epochs: non_neg_integer(),
          data_used: String.t() | nil,
          coordinate_system: String.t(),
          orbit_type: String.t(),
          agency: String.t(),
          gnss_week: non_neg_integer(),
          seconds_of_week: float(),
          epoch_interval_s: float(),
          mjd: non_neg_integer(),
          mjd_fraction: float(),
          file_type: String.t() | nil,
          time_system: String.t(),
          time_scale: String.t(),
          pos_vel_base: float() | nil,
          clock_rate_base: float() | nil,
          satellites: [String.t()],
          satellite_accuracy_codes: [non_neg_integer()]
        }
end

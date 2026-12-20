defmodule Sidereon.UtcDateTime do
  @moduledoc false

  @type nif_tuple ::
          {{integer(), integer(), integer()}, {integer(), integer(), integer(), integer()}}

  @type input ::
          DateTime.t()
          | NaiveDateTime.t()
          | {{integer(), integer(), integer()}, {integer(), integer(), integer()}}
          | nif_tuple()

  @spec to_utc(DateTime.t()) :: DateTime.t()
  def to_utc(%DateTime{time_zone: "Etc/UTC", utc_offset: 0, std_offset: 0, calendar: Calendar.ISO} = dt),
    do: dt

  def to_utc(%DateTime{calendar: Calendar.ISO} = dt) do
    DateTime.shift_zone!(dt, "Etc/UTC", Calendar.UTCOnlyTimeZoneDatabase)
  end

  def to_utc(%DateTime{} = dt) do
    dt
    |> DateTime.shift_zone!("Etc/UTC", Calendar.UTCOnlyTimeZoneDatabase)
    |> DateTime.convert!(Calendar.ISO)
  end

  @spec to_nif_tuple(input()) :: nif_tuple()
  def to_nif_tuple(%DateTime{} = dt) do
    utc = to_utc(dt)
    {{utc.year, utc.month, utc.day}, {utc.hour, utc.minute, utc.second, elem(utc.microsecond, 0)}}
  end

  def to_nif_tuple(%NaiveDateTime{calendar: Calendar.ISO} = dt) do
    {{dt.year, dt.month, dt.day}, {dt.hour, dt.minute, dt.second, elem(dt.microsecond, 0)}}
  end

  def to_nif_tuple(%NaiveDateTime{} = dt) do
    iso = NaiveDateTime.convert!(dt, Calendar.ISO)
    {{iso.year, iso.month, iso.day}, {iso.hour, iso.minute, iso.second, elem(iso.microsecond, 0)}}
  end

  def to_nif_tuple({{_y, _m, _d}, {_h, _min, _s, _us}} = tuple), do: tuple
  def to_nif_tuple({{y, m, d}, {h, min, s}}), do: {{y, m, d}, {h, min, s, 0}}
end

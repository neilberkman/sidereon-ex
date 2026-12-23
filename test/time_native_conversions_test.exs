defmodule Sidereon.TimeNativeConversionsTest do
  use ExUnit.Case, async: true

  alias Sidereon.NIF

  @j2000 2_451_545.0

  test "a split Julian date carries whole days and keeps the :60 label of an inserted UTC second" do
    assert NIF.instant_split_julian_date({:julian_date, "GPST", @j2000, 1.0}) == {:ok, {@j2000 + 1, 0.0}}
    assert NIF.instant_split_julian_date({:julian_date, "GPST", @j2000, -0.25}) == {:ok, {@j2000 - 1, 0.75}}
    assert NIF.instant_split_julian_date({:nanos, "GPST", 43_200_000_000_000}) == {:ok, {@j2000 + 0.5, 0.0}}

    # 2016-12-31T23:59:60.5 UTC.
    label = {2_457_754.5, -0.5 / 86_400}
    assert NIF.utc_split_is_leap_label(elem(label, 0), elem(label, 1))
    refute NIF.utc_split_is_leap_label(@j2000 + 0.5, -0.5 / 86_400)
    assert NIF.instant_split_julian_date({:julian_date, "UTC", elem(label, 0), elem(label, 1)}) == {:ok, label}
  end

  test "the whole second of an epoch" do
    floor = fn scale, whole, seconds ->
      NIF.instant_floor_j2000_second({:julian_date, scale, whole, seconds / 86_400})
    end

    assert floor.("GPST", @j2000, 0.0) == {:ok, 0}
    assert floor.("GPST", @j2000, 0.75) == {:ok, 0}
    assert floor.("GPST", @j2000, 59.0) == {:ok, 59}
    assert floor.("GPST", 2_457_754.5, 0.0) == {:ok, 536_500_800}
    # A :60 label counts as the second after it.
    assert floor.("UTC", 2_457_754.5, -0.5) == {:ok, 536_500_800}

    assert for(second <- 0..86_399, do: floor.("GPST", 2_460_000.5, second)) ==
             for(second <- 0..86_399, do: {:ok, 730_555_200 + second})
  end

  test "an instant without a finite value or a known scale is refused" do
    assert {:error, _reason} = NIF.instant_split_julian_date({:julian_date, "GPST", 1.0e308, 0.0})
    assert {:error, _reason} = NIF.instant_split_julian_date({:nanos, "NONE", 0})
    assert {:error, _reason} = NIF.instant_floor_j2000_second({:julian_date, "GPST", 1.0e308, 0.0})
  end
end

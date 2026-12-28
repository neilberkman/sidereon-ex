defmodule Sidereon.InterfaceCoverageTest do
  use ExUnit.Case, async: true

  alias Sidereon.Interface.Coverage

  @feature %{"feature" => "a.one", "digest" => "111111111111", "title" => "One.", "items" => "a::one"}
  @row %{
    "feature" => "a.one",
    "digest" => "111111111111",
    "status" => "full",
    "names" => "Sidereon.SGP4.propagate/2",
    "reason" => ""
  }

  defp problems(rows, features \\ [@feature]), do: Coverage.problems(features, rows, &Coverage.public_function?/1)

  test "accepts a row that agrees with the engine and the package" do
    assert problems([@row]) == []
    assert problems([%{@row | "status" => "partial", "reason" => "No arrays."}]) == []
    assert problems([%{@row | "status" => "absent", "names" => "", "reason" => "No file paths."}]) == []
  end

  test "names each difference" do
    two = %{@feature | "feature" => "a.two"}

    for {rows, features, expected} <- [
          {[], [@feature], ["a.one: no row"]},
          {[], [], ["the engine lists no features"]},
          {[@row, %{@row | "feature" => "a.two"}], [@feature], ["a.two: the engine has no such feature"]},
          {[%{@row | "feature" => "a.two"}, @row], [@feature, two], ["the rows are not sorted by feature"]},
          {[@row, @row], [@feature], ["a.one: more than one row"]},
          {[%{@row | "digest" => "222222222222"}], [@feature], ["a.one: the feature has changed, digest 111111111111"]},
          {[%{@row | "status" => "most"}], [@feature], [~s(a.one: unknown status "most")]},
          {[%{@row | "names" => ""}], [@feature], ["a.one: no names"]},
          {[%{@row | "reason" => "Some."}], [@feature], ["a.one: a reason beside full"]},
          {[%{@row | "status" => "partial"}], [@feature], ["a.one: no reason"]},
          {[%{@row | "status" => "absent"}], [@feature], ["a.one: names beside absent", "a.one: no reason"]},
          {[%{@row | "names" => "Sidereon.SGP4.propagate/9"}], [@feature],
           ["a.one: no public function Sidereon.SGP4.propagate/9"]}
        ] do
      assert problems(rows, features) == expected
    end
  end

  test "only documented functions of documented modules are public" do
    assert Coverage.public_function?("Sidereon.SGP4.propagate_batch/2")
    assert Coverage.public_function?("Sidereon.SGP4.propagate_batch/3")
    refute Coverage.public_function?("Sidereon.SGP4.propagate_batch/1")
    # Hidden from the documentation.
    refute Coverage.public_function?("Sidereon.GNSS.Time.scale_abbrev/1")
    refute Coverage.public_function?("Sidereon.NIF.sp3_merge/14")
    refute Coverage.public_function?("Sidereon.NoSuchModule.call/1")
    refute Coverage.public_function?("not a name")
  end
end

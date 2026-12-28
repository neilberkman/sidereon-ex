defmodule Sidereon.InterfaceCasesTest do
  @moduledoc """
  Runs the cases that all packages of Sidereon share, which are part of the engine,
  through the public functions of this package. `interface/case-exceptions.tsv` names
  the results that differ, with the reason: `what` is the name of a value, or `error`,
  `error.field`, `values`, `input` or `run` for a refusal, for the input that it names,
  for results, for a member of the case that the call does not take, or for a case that is
  not run at all.
  """
  use ExUnit.Case, async: true

  alias Sidereon.Interface.Case
  alias Sidereon.Interface.Earth
  alias Sidereon.Interface.Files
  alias Sidereon.Interface.Geometry
  alias Sidereon.Interface.Members
  alias Sidereon.Interface.Messages
  alias Sidereon.Interface.Orbits
  alias Sidereon.Interface.Positioning
  alias Sidereon.Interface.Products

  @exceptions Path.expand("../interface/case-exceptions.tsv", __DIR__)

  defp calls,
    do: Enum.reduce([Products, Orbits, Positioning, Earth, Geometry, Messages], %{}, &Map.merge(&2, &1.calls()))

  defp exceptions do
    rows = Files.read_tsv!(@exceptions, ~w(case what reason))
    assert rows == Enum.uniq_by(rows, &{&1["case"], &1["what"]})
    for row <- rows, String.trim(row["reason"]) == "", do: flunk("#{row["case"]}: an exception without a reason")
    Enum.group_by(rows, & &1["case"], & &1["what"])
  end

  test "every shared case gives the stated result" do
    {calls, exceptions, cases} = {calls(), exceptions(), Case.read_all!()}
    ids = Enum.map(cases, & &1["id"])
    assert ids == Enum.uniq(ids)

    {not_run, run} = Enum.split_with(cases, &("run" in Map.get(exceptions, &1["id"], [])))

    problems =
      for(id <- Map.keys(exceptions) -- ids, do: "#{id}: an exception for a case that does not exist") ++
        (run
         |> Task.async_stream(&problems(&1, calls, Map.get(exceptions, &1["id"], [])), timeout: :infinity)
         |> Enum.flat_map(fn {:ok, problems} -> problems end))

    assert problems == [], "#{length(problems)} differences:\n" <> Enum.join(problems, "\n")

    differing = exceptions |> Map.values() |> Enum.map(&length/1) |> Enum.sum()
    IO.puts("\n#{length(run)} shared cases ran, #{length(not_run)} did not; #{differing} exceptions")
  end

  defp problems(%{"format" => 1, "id" => id, "call" => call} = shared, calls, excepted) do
    case calls do
      %{^call => adapter} ->
        [input, options] = for name <- ["input", "options"], do: Members.new(shared[name] || %{}, name)
        differences = Case.differences(shared["expect"], outcome(adapter, input, options))
        unread = Enum.flat_map([input, options], &Members.unread/1)
        found = differences ++ if(unread == [], do: [], else: [{"input", "not read: #{Enum.join(unread, ", ")}"}])
        names = Enum.map(found, &elem(&1, 0))

        for({name, text} <- found, name not in excepted, do: "#{id}: #{name}: #{text}") ++
          for(name <- excepted -- names, do: "#{id}: the exception for #{name} is not needed")

      %{} ->
        ["#{id}: no adapter for the call #{call}"]
    end
  end

  defp problems(shared, _calls, _excepted), do: ["#{shared["id"]}: not a case of format 1"]

  defp outcome(adapter, input, options) do
    adapter.(input, options)
  rescue
    error -> {:error, "raised", nil, Exception.format(:error, error, __STACKTRACE__)}
  end
end

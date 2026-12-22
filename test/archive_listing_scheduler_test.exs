defmodule Sidereon.ArchiveListingSchedulerTest do
  @moduledoc """
  Scheduler safety for `Sidereon.GNSS.Data.parse_archive_listing/1`.

  An archive-listing body is untrusted in size: AIUB's public whole-tree CSV is
  roughly 426k rows. A NIF that parses one on an ordinary scheduler occupies
  that scheduler until it returns and cannot be preempted, so unrelated
  processes stop running. That is a property of the scheduling annotation, not
  of how fast the parser happens to be, so it is proven structurally here
  rather than with a wall-clock bound.

  The check needs a VM with a single normal scheduler (`+S 1:1`); with the
  default scheduler count a blocked scheduler is invisible because the other
  schedulers keep running. A peer node supplies that.
  """
  use ExUnit.Case, async: false

  # Large enough that an ordinary-scheduler parse would visibly stall the
  # heartbeat, while staying quick to generate.
  alias Sidereon.GNSS.Data

  @rows 50_000
  @heartbeat_ms 1

  # A busy host can take the single scheduler of the peer off its core during
  # one parse. A parse on that scheduler starves the heartbeat in every attempt.
  @attempts 10

  # The limits below only bound the wait on a busy host; none is measured.
  @tag timeout: 600_000
  test "parsing a large listing does not starve a single normal scheduler" do
    peer = start_peer([~c"+S", ~c"1:1"])

    # Load the NIF on the peer before timing anything.
    {:ok, _} = :peer.call(peer, Data, :parse_archive_listing, ["a;1;;x"], 120_000)

    # A heartbeat with a 1 ms cadence should tick roughly once per millisecond
    # of parse. Require a quarter of that: generous next to scheduling jitter,
    # and far above the handful of ticks a starved heartbeat manages. With
    # DirtyCpu the parse runs off the normal scheduler and the heartbeat keeps
    # its cadence; on an ordinary scheduler it cannot run until the parse
    # returns, so its count stays near zero however long the parse takes.
    # One attempt that keeps the cadence is enough: it cannot happen on an
    # ordinary scheduler. A floor of 2 or more keeps a very short parse from
    # passing without a heartbeat.
    assert_cadence(fn -> probe(peer, :heartbeat_ticks_during_parse, @rows) end)
  end

  @tag timeout: 600_000
  test "the end of a long NTRIP sourcetable does not starve a single normal scheduler" do
    peer = start_peer([~c"+S", ~c"1:1"])
    assert_cadence(fn -> probe(peer, :heartbeat_ticks_during_finish, 40_000) end)
  end

  # A stream that waited for a dirty scheduler would get its payload after the
  # parses that queued before it.
  @tag timeout: 600_000
  test "NTRIP input does not wait for long calls on the dirty schedulers" do
    # With one normal scheduler all parses are queued before the stream starts.
    peer = start_peer([~c"+S", ~c"1:1", ~c"+SDcpu", ~c"1:1"])
    {:ok, _} = :peer.call(peer, Data, :parse_archive_listing, ["a;1;;x"], 120_000)
    calls = 4

    for payload <- ["abc", :binary.copy("abcdefgh", 1250)] do
      args = [4 * @rows, calls, payload]

      ended =
        Enum.reduce_while(1..@attempts, [], fn _, seen ->
          n = :peer.call(peer, Sidereon.SchedulerProbe, :parses_ended_before_payload, args, 300_000)
          if n < calls - 1, do: {:halt, [n | seen]}, else: {:cont, [n | seen]}
        end)

      assert hd(ended) < calls - 1,
             "a payload of #{byte_size(payload)} bytes was processed after #{inspect(Enum.reverse(ended))} " <>
               "of #{calls} queued calls in all attempts"
    end
  end

  defp assert_cadence(probe) do
    attempts =
      Enum.reduce_while(1..@attempts, [], fn _, seen ->
        {ticks, parse_ms} = probe.()
        attempt = {ticks, max(trunc(parse_ms / @heartbeat_ms / 4), 2), parse_ms}
        if kept_cadence?(attempt), do: {:halt, [attempt | seen]}, else: {:cont, [attempt | seen]}
      end)

    assert Enum.any?(attempts, &kept_cadence?/1),
           "the heartbeat never kept its cadence during a parse, as {ticks, expected at least, parse ms}: " <>
             "#{inspect(Enum.reverse(attempts))}. The normal scheduler was starved, " <>
             "which means the native call is not scheduled as dirty CPU work"
  end

  defp start_peer(flags) do
    # The peer talks over its standard I/O rather than Erlang distribution, so
    # neither this VM nor the peer needs a node name or a running epmd. That
    # keeps the test hermetic: CI runners have no epmd, and a test that only
    # passed where one happened to be running would be measuring the host.
    {:ok, peer, _node} =
      :peer.start_link(%{
        connection: :standard_io,
        wait_boot: 120_000,
        args: flags ++ code_path_args()
      })

    # `start_link` ties the peer's lifetime to this process, so by the time
    # `on_exit` runs the peer is usually already gone.
    on_exit(fn ->
      try do
        :peer.stop(peer)
      catch
        :exit, _ -> :ok
      end
    end)

    peer
  end

  defp probe(peer, function, rows),
    do: :peer.call(peer, Sidereon.SchedulerProbe, function, [rows, @heartbeat_ms], 300_000)

  defp kept_cadence?({ticks, floor, _parse_ms}), do: ticks >= floor

  defp code_path_args do
    Enum.flat_map(:code.get_path(), fn dir -> [~c"-pa", dir] end)
  end
end

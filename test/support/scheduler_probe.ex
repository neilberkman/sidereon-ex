defmodule Sidereon.SchedulerProbe do
  @moduledoc """
  Peer-side helper for the scheduler tests.

  This lives in `test/support` rather than in the test file because ExUnit
  compiles test modules in memory: a peer node has no copy of them and cannot
  run a closure defined there. `test/support` is compiled to disk for the test
  environment, so the peer picks this module up from the shared code path.
  """

  alias Sidereon.GNSS.Data
  alias Sidereon.GNSS.Ntrip
  alias Sidereon.NIF

  @doc """
  Build a `rows`-row AIUB-format CSV body.

  Generated on the node that will parse it, so a multi-megabyte body is never
  shipped across the distribution link.
  """
  @spec listing_body(pos_integer()) :: binary()
  def listing_body(rows) do
    Enum.map_join(1..rows, "\n", fn i ->
      "CODE/2026/COD0OPSFIN_2026#{rem(i, 365)}0000_01D_05M_ORB_#{i}.SP3;123456;2026-01-01 00:00:00;x"
    end)
  end

  @doc """
  Parse a generated `rows`-row listing while a heartbeat counts how often it
  is scheduled, and return `{heartbeat_ticks, parse_ms}`.

  The heartbeat is the observation; the parse is the disturbance. A parse that
  occupies the single normal scheduler leaves the heartbeat unable to run for
  the whole parse, so its tick count stays near zero no matter how long the
  parse takes. A dirty-CPU parse leaves the heartbeat running at its cadence
  throughout, so ticks scale with parse duration.

  Ticks are counted on the heartbeat's own timeline and the parse is timed on
  the caller's, so the two are compared directly rather than inferred from a
  gap the starved heartbeat could never record.
  """
  @spec heartbeat_ticks_during_parse(pos_integer(), pos_integer()) ::
          {non_neg_integer(), float()}
  def heartbeat_ticks_during_parse(rows, heartbeat_ms) do
    body = listing_body(rows)
    heartbeat_ticks(heartbeat_ms, fn -> {:ok, _objects} = Data.parse_archive_listing(body) end)
  end

  @doc """
  The same for the end of an NTRIP connection with a sourcetable of `rows`
  records that has no terminator.
  """
  @spec heartbeat_ticks_during_finish(pos_integer(), pos_integer()) ::
          {non_neg_integer(), float()}
  def heartbeat_ticks_during_finish(rows, heartbeat_ms) do
    {:ok, config} = Ntrip.config("caster.invalid", version: :rev1)
    machine = NIF.ntrip_machine_new(config)
    record = "STR;MOUNT;ID;RTCM 3.2;1004(1);2;GPS;NET;USA;40.0;-105.0;1;0;GEN;none;B;N;9600;misc\r\n"
    [] = NIF.ntrip_machine_push(machine, "SOURCETABLE 200 OK\r\n" <> :binary.copy(record, rows))
    heartbeat_ticks(heartbeat_ms, fn -> [{:sourcetable, _table}] = NIF.ntrip_machine_finish(machine) end)
  end

  defp heartbeat_ticks(heartbeat_ms, call) do
    parent = self()
    heartbeat = spawn(fn -> loop(0, heartbeat_ms) end)

    started = System.monotonic_time()
    call.()
    parse_ms = System.convert_time_unit(System.monotonic_time() - started, :native, :microsecond) / 1000.0

    send(heartbeat, {:stop, parent})

    receive do
      {:ticks, n} -> {n, parse_ms}
    after
      60_000 -> {0, parse_ms}
    end
  end

  @doc """
  Start `calls` parses of a `rows`-row listing, which queue for the dirty CPU
  schedulers, then an NTRIP stream with `payload` in one input. Return how many of
  the parses had ended when the stream had processed it.
  """
  @spec parses_ended_before_payload(pos_integer(), pos_integer(), binary()) :: non_neg_integer()
  def parses_ended_before_payload(rows, calls, payload) do
    # The last row is refused, so a call ends with a small result. A process that
    # gets a large one is still busy with it on the normal scheduler afterwards.
    body = listing_body(rows) <> "\nbad"
    parent = self()

    parses =
      for _ <- 1..calls do
        spawn_link(fn ->
          send(parent, :parse_starts)
          {:error, _reason} = NIF.data_parse_archive_listing(body)
          send(parent, {:parse_ended, self()})
        end)
      end

    for _ <- parses, do: receive(do: (:parse_starts -> :ok))

    {:ok, _pid} =
      Ntrip.Stream.start_link(
        host: "caster.invalid",
        mountpoint: "MOUNT",
        version: :rev1,
        sink: parent,
        sink_mode: :rtcm,
        transport_fun: fn _request, _opts -> {:ok, ["ICY 200 OK\r\n\r\n" <> payload]} end
      )

    receive(do: ({:ntrip, _ref, {:payload, ^payload}} -> :ok))
    receive(do: ({:ntrip, _ref, {:down, :normal}} -> :ok))
    ended = Enum.count(parses, &ended?/1)
    for pid <- parses, Process.alive?(pid), do: receive(do: ({:parse_ended, ^pid} -> :ok))
    ended
  end

  defp ended?(pid) do
    receive do
      {:parse_ended, ^pid} -> true
    after
      0 -> false
    end
  end

  defp loop(n, heartbeat_ms) do
    receive do
      {:stop, from} -> send(from, {:ticks, n})
    after
      heartbeat_ms -> loop(n + 1, heartbeat_ms)
    end
  end
end

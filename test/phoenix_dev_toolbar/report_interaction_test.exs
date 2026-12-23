defmodule PhoenixDevToolbar.Report.InteractionTest do
  @moduledoc false
  # The window and bucket rules of `Report.interaction/2` (ADR 13) on built
  # events and an injected clock. Times are milliseconds.
  use ExUnit.Case, async: true

  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.Report.Interaction
  alias PhoenixDevToolbar.Session

  @sid "live"
  @lv :lv
  @task :task
  @other_task :other_task

  @already_running "A task was already running when the event started: wait for it, then " <>
                     "trigger the event again."
  @polling "The page keeps running on its own (a poll or steady broadcasts): trust only " <>
             "callback and tasks, or pause it and trigger the event again."
  @resumed "Something ran after a silence: read again with a larger quiet_ms. If that never " <>
             "settles, the page polls: trust only callback and tasks."

  # Pids are only compared: atoms stand for them.
  defp callback(seq, at, opts \\ []) do
    data = %{
      callback: Keyword.get(opts, :callback, :handle_event),
      view: DemoWeb.PageLive,
      component: Keyword.get(opts, :component),
      event: Keyword.get(opts, :event, "save"),
      error: Keyword.get(opts, :error),
      async_more: Keyword.get(opts, :more, false),
      async_inflight: Keyword.get(opts, :inflight, []),
      async_pids: Keyword.get(opts, :async, []),
      async_running: Keyword.get(opts, :running, [])
    }

    event(seq, :live_view, :callback, data, at, Keyword.put_new(opts, :us, 10))
  end

  defp render(seq, at, opts), do: event(seq, :live_view, :render, %{}, at, opts)

  defp query(seq, at, opts) do
    data = %{
      sql: Keyword.get(opts, :sql, "SELECT 1"),
      stacktrace: Keyword.get(opts, :stacktrace, []),
      result: Keyword.get(opts, :result, {:ok, 1}),
      pids: Keyword.get(opts, :pids, [@lv]),
      caller?: Keyword.get(opts, :caller?, false)
    }

    event(seq, :ecto, :query, data, at, Keyword.put_new(opts, :us, 1))
  end

  defp event(seq, plugin, kind, data, at, opts) do
    %Event{
      sid: Keyword.get(opts, :sid, @sid),
      seq: seq,
      span: Keyword.get(opts, :span, seq),
      plugin: plugin,
      kind: kind,
      at: at * 1000,
      duration: Keyword.get(opts, :us, 1) * 1000,
      data: data
    }
  end

  defp session(attrs \\ []),
    do: struct!(%Session{sid: @sid, kind: :live_view, started_at: 0}, attrs)

  defp build(events, opts \\ []) do
    {sessions, opts} = Keyword.pop(opts, :sessions, [session()])
    {alive, opts} = Keyword.pop(opts, :alive, [])
    {now, opts} = Keyword.pop(opts, :now, 100_000)
    {idle?, opts} = Keyword.pop(opts, :idle?, true)

    Interaction.build(
      events,
      sessions,
      Keyword.merge(
        [quiet_ms: 500, now: now * 1000, alive?: &(&1 in alive), idle?: idle?, patterns: []],
        opts
      )
    )
  end

  defp counts(result),
    do: Map.new([:total, :callback, :tasks, :follow_up, :inferred], &{&1, result[&1].count})

  describe "picking the event" do
    test "the newest handle_event, or the newest of that name" do
      events = [
        callback(1, 1000, event: "save"),
        callback(2, 2000, event: "delete"),
        callback(3, 3000, event: "save"),
        callback(4, 4000, callback: :handle_params, event: nil)
      ]

      assert %{seq: 3, event: "save"} = build(events)
      assert %{seq: 2} = build(events, event: "delete")
      assert build(events, event: "nope") == nil
      assert build([]) == nil
    end

    test "carries the event's own facts" do
      assert %{
               sid: @sid,
               seq: 1,
               span: 1,
               at: %DateTime{},
               view: DemoWeb.PageLive,
               component: DemoWeb.CounterComponent,
               duration_us: 10_000,
               error: nil
             } = build([callback(1, 1000, component: DemoWeb.CounterComponent)])
    end
  end

  describe "buckets" do
    test "are disjoint: callback, tasks, follow_up, inferred" do
      events = [
        query(1, 995, span: 3, pids: [@lv]),
        # A task query while the callback still runs shares its span.
        query(2, 999, span: 3, pids: [@task, @lv]),
        callback(3, 1000, span: 3, async: [@task]),
        query(4, 1005, span: 5, pids: [@lv]),
        render(5, 1006, span: 5),
        query(6, 1010, span: 7, pids: [@task, @lv]),
        query(7, 1020, span: 8, pids: [@lv])
      ]

      result = build(events)

      assert counts(result) == %{total: 5, callback: 1, tasks: 2, follow_up: 1, inferred: 1}
      assert result.tasks.started == 1
      assert result.total.total_us == 5000
      assert result.window_us == 30_000
      assert result.settled and result.usable and result.reason == nil
    end

    test "leave transaction statements and framework noise apart" do
      events = [
        query(1, 995, span: 9, sql: "begin"),
        query(2, 996, span: 9, sql: "commit", result: {:error, "no"}),
        query(3, 997, span: 9, sql: "SELECT version FROM schema_migrations"),
        query(4, 998, span: 9),
        callback(5, 1000, span: 9)
      ]

      result = build(events)

      assert result.total == %{count: 1, total_us: 1000}
      assert result.transactions == %{count: 2, failed: 1, total_us: 2000}
      assert result.noise == %{count: 1, total_us: 1000}
    end

    test "group queries by bucket, caller and SQL, most first, at most 50" do
      many = for n <- 1..60, do: query(n, 900 + n, span: 100, sql: "SELECT #{n}")

      twice =
        for n <- 61..62,
            do: query(n, 995, span: 100, sql: "SELECT twice", stacktrace: ["lib/a.ex:1: A.a/0"])

      result = build(Enum.concat([many, twice, [callback(63, 1000, span: 100, us: 200)]]))

      assert [%{bucket: :callback, sql: "SELECT twice", count: 2, total_us: 2000} | _] =
               result.groups

      assert length(result.groups) == 50
      assert result.groups_total == 61
    end
  end

  describe "the window" do
    test "closes at the first gap longer than quiet_ms" do
      events = [
        callback(1, 1000),
        query(2, 1400, []),
        query(3, 1800, []),
        query(4, 2400, [])
      ]

      assert counts(build(events)).inferred == 2
      assert counts(build(events, quiet_ms: 700)).inferred == 3
      refute build(events).overlapped
    end

    test "a slow task still counts, and so does what follows it" do
      events = [
        callback(1, 1000, async: [@task]),
        query(2, 5000, pids: [@task, @lv]),
        query(3, 5010, [])
      ]

      assert %{total: %{count: 2}, usable: true, window_us: 4_020_000} = build(events)
    end

    test "closes at the next event, which overlaps it" do
      events = [
        callback(1, 1000, event: "first", async: [@task]),
        callback(2, 1100, async: [@other_task], running: [@task]),
        query(3, 1110, span: 2),
        query(4, 1150, pids: [@other_task, @lv]),
        query(5, 1200, pids: [@task, @lv])
      ]

      first = build(events, event: "first")
      second = build(events)

      assert counts(first) == %{total: 1, callback: 0, tasks: 1, follow_up: 0, inferred: 0}
      assert first.overlapped
      assert first.reason == "Another event ran before this one settled: trigger it alone."

      assert counts(second) == %{total: 2, callback: 1, tasks: 1, follow_up: 0, inferred: 0}
      assert second.overlapped
      refute second.usable

      assert second.reason == @already_running
    end

    test "a next event after the quiet time does not overlap" do
      events = [callback(1, 1000, event: "first"), callback(2, 2000)]

      assert %{overlapped: false, usable: true} = build(events, event: "first")
    end

    test "a task already running is not credited, and makes the count unusable" do
      events = [
        query(1, 995, span: 2, pids: [@other_task, @lv]),
        callback(2, 1000, span: 2, running: [@other_task]),
        query(3, 1010, pids: [@other_task, @lv])
      ]

      assert %{total: %{count: 0}, usable: false, reason: @already_running} = build(events)
    end

    test "stops after 30 s of activity without a pause" do
      events = [callback(1, 1000) | for(n <- 1..100, do: query(n + 1, 1000 + n * 400, []))]
      result = build(events)

      assert result.inferred.count == 75
      assert result.usable == false
      assert result.reason == @polling
    end

    test "a silence bridged by the event's task is a pause" do
      events = [
        callback(1, 1000, async: [@task]),
        query(2, 45_000, pids: [@task, @lv]),
        query(3, 45_010, [])
      ]

      assert %{total: %{count: 2}, usable: true} = build(events)
    end
  end

  describe "tasks and processes that are not the event's" do
    test "a task a callback listed before the event, and what it lands in" do
      events = [
        callback(1, 100, callback: :mount, event: nil, inflight: [@other_task]),
        callback(2, 1000),
        query(3, 1100, pids: [@other_task, @lv]),
        query(4, 1110, [])
      ]

      assert %{total: %{count: 1}, usable: false, reason: @already_running} = build(events)
    end

    test "a task first listed inside the window is the event's consequence" do
      events = [
        callback(1, 1000),
        callback(2, 1020, callback: :handle_params, event: nil, inflight: [@other_task]),
        query(3, 1100, pids: [@other_task, @lv])
      ]

      assert %{total: %{count: 1}, inferred: %{count: 1}, usable: true} = build(events)
    end

    test "a detached process that had queried before, even in the callback's span" do
      events = [
        query(1, 100, span: 7, pids: [:detached, @lv], caller?: true),
        query(2, 995, span: 9, pids: [:detached, @lv], caller?: true),
        query(3, 996, span: 9, pids: [:child, @lv], caller?: true),
        callback(4, 1000, span: 9)
      ]

      assert %{total: %{count: 1}, callback: %{count: 1}, reason: @already_running} =
               build(events)
    end

    test "a child that queries twice in the callback stays in it" do
      events = [
        query(1, 995, span: 9, pids: [:child, @lv], caller?: true),
        query(2, 996, span: 9, pids: [:child, @lv], caller?: true),
        callback(3, 1000, span: 9)
      ]

      assert %{callback: %{count: 2}, usable: true} = build(events)
    end
  end

  describe "activity after a silence" do
    test "within 10 s of the window's end it may belong to the event" do
      result = build([callback(1, 1000), query(2, 9000, [])])

      assert %{total: %{count: 0}, usable: false, reason: @resumed} = result
    end

    test "more than 10 s later it does not, without tasks" do
      assert %{usable: true} = build([callback(1, 1000), query(2, 12_000, [])])
    end

    test "at any distance when the event started tasks" do
      events = [callback(1, 1000, async: [@task]), query(2, 60_000, [])]

      assert %{usable: false, reason: @resumed} = build(events)
    end

    test "at any distance when a callback of the window left a task in flight" do
      events = [
        callback(1, 1000),
        callback(2, 1020, callback: :handle_params, event: nil, inflight: [@other_task]),
        query(3, 60_000, [])
      ]

      assert %{usable: false, reason: @resumed} = build(events)
    end

    test "not the next event's" do
      events = [callback(1, 1000, event: "first"), callback(2, 3000), query(3, 3010, [])]

      assert %{usable: true} = build(events, event: "first")
    end
  end

  describe "usable" do
    test "not with more than 20 tasks" do
      assert %{usable: false, reason: "More than 20 async tasks at once" <> _} =
               build([callback(1, 1000, more: true)])
    end

    test "not while a LiveView of the page is busy or has tasks in flight" do
      result = build([callback(1, 1000)], idle?: false)

      assert %{settled: false, usable: false} = result

      assert result.reason ==
               "The LiveView is busy or has async tasks in flight: read it again when they are done."
    end

    test "a page active for more than 10 s is not told to wait" do
      events = [callback(1, 1000) | for(n <- 1..30, do: query(n + 1, 1000 + n * 400, []))]

      assert %{settled: false, reason: @polling} = build(events, now: 13_100)
    end

    test "not while a task of the event runs" do
      result = build([callback(1, 1000, async: [@task])], alive: [@task])

      assert %{settled: false, usable: false} = result

      assert result.reason ==
               "A task this event started is still running: read it again when done."
    end

    test "not until the page has been quiet for quiet_ms" do
      result = build([callback(1, 1000), query(2, 1100, [])], now: 1500)

      assert %{settled: false, usable: false} = result
      assert result.reason == "Not settled yet: read it again after quiet_ms."
      assert build([callback(1, 1000), query(2, 1100, [])], now: 1600).settled
    end

    test "not when the event raised" do
      result = build([callback(1, 1000, error: "** (RuntimeError) boom")])

      assert %{error: "** (RuntimeError) boom", usable: false} = result
      assert result.reason == "The event raised: fix the error, then trigger it again."
    end

    test "not when the session dropped events" do
      result = build([callback(1, 1000)], sessions: [session(dropped: 1)])

      refute result.usable

      assert result.reason ==
               "The session dropped events, so the count may be short: reload the page and trigger the event alone."
    end

    test "not when trimming reached the window" do
      events = [callback(2, 1000, span: 2), query(3, 1010, [])]
      result = build(events, sessions: [session(trimmed: 5)])

      refute result.usable

      assert result.reason ==
               "Trimming reached this event's queries: reload the page and trigger the event again."
    end

    test "still when an older query survived the trim" do
      events = [query(1, 100, []), callback(2, 1000, span: 2), query(3, 1010, [])]

      assert %{usable: true} = build(events, sessions: [session(trimmed: 5)])
    end
  end

  # `at` and `us` in milliseconds, as for the other events.
  describe "traced messages (ADR 19)" do
    defp message(seq, at, opts) do
      data = %{
        callback: Keyword.get(opts, :callback, :handle_info),
        message: Keyword.get(opts, :message, ":tick"),
        pid: @lv,
        component: nil,
        async_ref: Keyword.get(opts, :ref),
        crashed?: Keyword.get(opts, :crashed?, false),
        skipped: 0
      }

      event(seq, :live_view_message, :message, data, at, opts)
    end

    defp with_refs(event, refs), do: put_in(event.data[:async_refs], refs)

    test "a message without a query keeps the window open" do
      events = [
        callback(1, 1000),
        message(2, 1400, us: 30),
        query(3, 1800, span: 90),
        message(4, 1810, us: 20, message: ":late")
      ]

      assert counts(build(events)).inferred == 1
      assert [%{message: ":late"}] = build(events).groups
    end

    test "the handle_async of an own task is in tasks, past the quiet gap too" do
      events = [
        callback(1, 1000, async: [@task]) |> with_refs([:ref]),
        query(2, 1005, us: 1, pids: [@task, @lv], caller?: true, span: 1),
        query(4, 5000, span: 90),
        message(5, 5010, us: 20, callback: :handle_async, ref: :ref, message: ":load")
      ]

      result = build(events)

      assert counts(result) == %{total: 2, callback: 0, tasks: 2, follow_up: 0, inferred: 0}

      assert Enum.sort(Enum.map(result.groups, &{&1.bucket, &1.message})) ==
               [{:tasks, nil}, {:tasks, ":load"}]
    end

    test "the handle_async of an earlier event's task never counts" do
      events = [
        callback(1, 100, event: "old", async: [@task]) |> with_refs([:old]),
        callback(2, 1000, running: [@task]),
        query(3, 1105, span: 90),
        message(4, 1110, us: 10, callback: :handle_async, ref: :old)
      ]

      result = build(events)

      assert result.total.count == 0
      refute result.usable
    end

    test "a crashed message after the event makes it unusable" do
      events = [callback(1, 1000), message(2, 1100, crashed?: true)]

      assert %{usable: false, reason: "The LiveView has exited" <> _} = build(events)
    end

    test "a crash before the event does not" do
      events = [message(1, 100, crashed?: true), callback(2, 1000)]

      assert %{usable: true} = build(events)
    end
  end
end

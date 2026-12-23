defmodule PhoenixDevToolbar.Report.Interaction do
  @moduledoc false
  # The queries one `handle_event` caused, behind `Report.interaction/2`
  # (ADR 13). Pure: events and sessions in, a map out, the clock and the
  # liveness of a pid injected.

  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.QueryFrames
  alias PhoenixDevToolbar.Report.Messages
  alias PhoenixDevToolbar.Session
  alias PhoenixDevToolbar.Truncate

  @sql_preview 160
  @max_groups 50
  # A window never outlives this much activity without a pause.
  @cap_us 30_000_000
  # Activity this soon after the silence that closed the window may belong to it.
  @after_us 10_000_000
  # A page active this long without a pause polls: waiting will not settle it.
  @polling_us 10_000_000
  @buckets [:callback, :tasks, :follow_up, :inferred]

  @type opts :: [
          event: String.t() | nil,
          quiet_ms: pos_integer(),
          now: integer(),
          alive?: (pid() -> boolean()),
          idle?: boolean(),
          exited: MapSet.t(Session.sid()),
          patterns: [QueryFrames.pattern()]
        ]

  @doc "The async tasks every `handle_event` of `events` started."
  @spec started_tasks([Event.t()]) :: [pid()]
  def started_tasks(events),
    do: events |> handle_events() |> Enum.flat_map(&tasks/1) |> Enum.uniq()

  @doc """
  `events` and `sessions` are those of one page. `:now` is in the events' unit
  (system time, microseconds), `:idle?` false when a LiveView of the page has
  tasks in flight or did not answer, `:exited` the sids whose LiveView process
  is gone. Nil without a matching `handle_event`.
  """
  @spec build([Event.t()], [Session.t()], opts()) ::
          PhoenixDevToolbar.Report.interaction() | nil
  def build(events, sessions, opts) do
    handled = handle_events(events)

    case pick(handled, opts[:event]) do
      nil -> nil
      event -> measure(event, handled, events, sessions, opts)
    end
  end

  defp handle_events(events) do
    for %Event{plugin: :live_view, kind: :callback, data: %{callback: :handle_event}} = e <-
          events,
        do: e
  end

  defp pick(handled, name) do
    handled
    |> Enum.filter(&(name == nil or &1.data.event == name))
    |> Enum.max_by(& &1.seq, fn -> nil end)
  end

  defp measure(%Event{} = event, handled, events, sessions, opts) do
    quiet_us = Keyword.fetch!(opts, :quiet_ms) * 1000
    start = start(event)
    own = MapSet.new(tasks(event))
    others = Enum.reject(handled, &(&1.seq == event.seq))
    queries = for %Event{plugin: :ecto, kind: :query} = query <- events, do: query
    traced = traced(events, event, others)

    {mine, rest} =
      Enum.split_with(
        queries,
        &(ran_by?(&1, own) or within?(&1, traced.joined, traced.own_seqs))
      )

    bounds = %{
      next: next_start(others, start, event.seq),
      own_last: (mine ++ traced.own) |> Enum.map(&start/1) |> Enum.max(fn -> nil end),
      quiet_us: quiet_us,
      # The callback itself is not held to the cap: it is measured from its end.
      since: event.at
    }

    walked = events |> activity(event, start) |> walk(event.at, bounds)
    in_window = MapSet.new(walked.items, & &1.seq)

    foreign? = foreign(event, others, events, queries)

    {already_running, counted_rest} =
      rest
      |> Enum.filter(&(MapSet.member?(in_window, &1.seq) or same_span?(&1, event)))
      |> Enum.split_with(&(foreign?.(&1) or within?(&1, traced.joined, traced.other_seqs)))

    counted = Enum.sort_by(mine ++ counted_rest, & &1.seq)
    finish = Enum.max([walked.latest | Enum.map(mine ++ traced.own, & &1.at)])
    quiet? = Keyword.fetch!(opts, :now) - finish >= quiet_us

    state = %{
      error: event.data[:error],
      dropped?: Enum.any?(sessions, &(&1.dropped > 0)),
      trimmed?:
        trim_reached?([event | walked.items ++ counted], counted, queries, sessions, start),
      more?: event.data[:async_more] == true,
      already?: Map.get(event.data, :async_running, []) != [] or already_running != [],
      next?: walked.closed == :next,
      running?: Enum.any?(own, Keyword.fetch!(opts, :alive?)),
      idle?: Keyword.fetch!(opts, :idle?),
      unrecorded?: unrecorded?(event, traced.own),
      exited?: exited?(opts, event, traced.all, start),
      polling?: walked.closed == :cap or (not quiet? and finish - walked.since > @polling_us),
      resumed?:
        resumed?(walked, bounds.next, MapSet.size(own) > 0 or led_to_tasks?(walked, event)),
      quiet?: quiet?
    }

    result(event, counted, events, state, Keyword.fetch!(opts, :patterns), %{
      window_us: max(finish - start, 0),
      started: MapSet.size(own),
      joined: traced.joined,
      own_messages: traced.own_seqs
    })
  end

  # The traced messages (ADR 19): the one of each query, the `handle_async` of
  # the event's own tasks, told by the task's ref, and those of other events'.
  defp traced(events, event, others) do
    messages = Messages.messages(events)
    own = handled_by(messages, Map.get(event.data, :async_refs, []))
    other = handled_by(messages, Enum.flat_map(others, &Map.get(&1.data, :async_refs, [])))

    %{
      all: messages,
      joined: Messages.join(events),
      own: own,
      own_seqs: MapSet.new(own, & &1.seq),
      other_seqs: MapSet.new(other, & &1.seq)
    }
  end

  defp handled_by(messages, refs) do
    refs = MapSet.new(refs)

    Enum.filter(messages, fn %Event{data: data} ->
      data.callback == :handle_async and MapSet.member?(refs, data.async_ref)
    end)
  end

  # The tracer lost the `handle_async` of a task of the event (its limits, a
  # pause), or has not stored it yet: its queries may be missing, or guesses.
  defp unrecorded?(%Event{data: %{async_traced?: true, async_refs: refs}}, own) do
    recorded = MapSet.new(own, & &1.data.async_ref)
    Enum.any?(refs, &(not MapSet.member?(recorded, &1)))
  end

  defp unrecorded?(_event, _own), do: false

  defp within?(%Event{seq: seq}, joined, message_seqs) do
    case joined do
      %{^seq => message} -> MapSet.member?(message_seqs, message.seq)
      _no_message -> false
    end
  end

  # Its process is gone, or a traced message crashed since the event started.
  defp exited?(opts, event, messages, start) do
    opts |> Keyword.get(:exited, MapSet.new()) |> MapSet.member?(event.sid) or
      Enum.any?(messages, &(&1.data.crashed? and start(&1) >= start))
  end

  # Whether a query belongs to a task that is not the event's: one already
  # running at its start, one another event started, one a callback listed
  # before it, or a detached process that had queried the page before.
  defp foreign(event, others, events, queries) do
    listed =
      for %Event{plugin: :live_view, kind: :callback, seq: seq, data: data} <- events,
          seq < event.seq,
          key <- [:async_pids, :async_inflight, :async_running],
          pid <- Map.get(data, key, []),
          do: pid

    pids =
      MapSet.new(
        listed ++
          Enum.flat_map(others, &tasks/1) ++ Map.get(event.data, :async_running, [])
      )

    detached =
      for %Event{data: %{pids: [pid | _]}} = query <- queries,
          query.seq < event.seq and not same_span?(query, event),
          into: MapSet.new(),
          do: pid

    fn query -> ran_by?(query, pids) or detached?(query, detached) end
  end

  # A child process (not the page's own) seen querying before the event.
  defp detached?(%Event{data: %{caller?: true, pids: [pid | _]}}, seen),
    do: MapSet.member?(seen, pid)

  defp detached?(_query, _seen), do: false

  # Whether a callback of the window left tasks in flight that the event's
  # callback did not: they are likely its consequence.
  defp led_to_tasks?(walked, event) do
    running = Map.get(event.data, :async_running, [])

    Enum.any?(walked.items, fn %Event{data: data} ->
      Map.get(data, :async_inflight, []) -- running != []
    end)
  end

  # Activity after the silence that closed the window, before the next event:
  # at any distance when the event started tasks.
  defp resumed?(%{closed: {:quiet, at}, latest: latest}, next, tasks?),
    do: (next == nil or at < next) and (tasks? or at - latest <= @after_us)

  defp resumed?(_walked, _next, _tasks?), do: false

  defp tasks(%Event{data: data}), do: Map.get(data, :async_pids, [])

  # An event occupies `[at - duration, at]`.
  defp start(%Event{at: at, duration: duration}), do: at - (duration || 0)

  defp ran_by?(%Event{data: data}, pids),
    do: Enum.any?(Map.get(data, :pids, []), &MapSet.member?(pids, &1))

  defp same_span?(%Event{sid: sid, span: span}, %Event{sid: sid, span: span}), do: true
  defp same_span?(_query, _event), do: false

  defp next_start(others, start, seq) do
    others
    |> Enum.filter(&({start(&1), &1.seq} > {start, seq}))
    |> Enum.map(&start/1)
    |> Enum.min(fn -> nil end)
  end

  # Callbacks, renders, traced messages and queries of the page that started in or after the
  # event, or ran in its span, oldest start first.
  defp activity(events, event, start) do
    events
    |> Enum.filter(fn item ->
      activity?(item) and item.seq != event.seq and
        (start(item) >= start or same_span?(item, event))
    end)
    |> Enum.sort_by(&{start(&1), &1.seq})
  end

  defp activity?(%Event{plugin: :ecto, kind: :query}), do: true
  defp activity?(%Event{plugin: :live_view, kind: kind}), do: kind in [:callback, :render]
  defp activity?(%Event{plugin: :live_view_message, kind: :message}), do: true
  defp activity?(_event), do: false

  # The items of the window, what closed it (`:open`, `:next`, `:cap` or
  # `{:quiet, start of what came after}`), the latest end in it and the start of
  # its last run of activity without a pause.
  defp walk(items, latest, bounds), do: walk(items, latest, bounds.since, bounds, [])

  defp walk([], latest, since, _bounds, acc), do: walked(acc, :open, latest, since)

  defp walk([item | rest], latest, since, bounds, acc) do
    at = start(item)
    pause? = at - latest > bounds.quiet_us

    cond do
      quiet_gap?(pause?, at, bounds.own_last) ->
        walked(acc, {:quiet, at}, latest, since)

      is_integer(bounds.next) and at >= bounds.next ->
        walked(acc, :next, latest, since)

      not pause? and at - since > @cap_us ->
        walked(acc, :cap, latest, since)

      true ->
        walk(rest, max(latest, item.at), run_start(pause?, at, since), bounds, [item | acc])
    end
  end

  defp walked(items, closed, latest, since),
    do: %{items: items, closed: closed, latest: latest, since: since}

  defp run_start(true, at, _since), do: at
  defp run_start(false, _at, since), do: since

  # A silence longer than `quiet_ms`, unless the event's own tasks query later.
  defp quiet_gap?(pause?, at, own_last), do: pause? and (own_last == nil or own_last < at)

  # The Store trims the oldest first: a session that still holds a query from
  # before the event lost none of the event's.
  defp trim_reached?(touched, counted, queries, sessions, start) do
    sids = MapSet.new(touched, & &1.sid)
    counted = MapSet.new(counted, & &1.seq)

    older =
      for query <- queries,
          query.at < start and not MapSet.member?(counted, query.seq),
          into: MapSet.new(),
          do: query.sid

    Enum.any?(sessions, fn session ->
      session.trimmed > 0 and MapSet.member?(sids, session.sid) and
        not MapSet.member?(older, session.sid)
    end)
  end

  defp result(event, counted, events, state, patterns, extra) do
    owned =
      for %Event{plugin: :live_view, kind: kind} = item <- events,
          kind in [:callback, :render],
          item.seq != event.seq,
          into: MapSet.new(),
          do: {item.sid, item.span}

    own = MapSet.new(tasks(event))
    {control, rows} = Enum.split_with(counted, &(QueryFrames.transaction(&1.data) != nil))
    {noise, rows} = Enum.split_with(rows, &(QueryFrames.noise(&1.data) != nil))
    mine = %{tasks: own, messages: extra.own_messages, joined: extra.joined}
    bucketed = Enum.map(rows, &{bucket(&1, event, mine, owned), &1})
    by_bucket = Enum.group_by(bucketed, &elem(&1, 0), &elem(&1, 1))
    tallies = Map.new(@buckets, &{&1, tally(Map.get(by_bucket, &1, []))})
    groups = groups(bucketed, extra.joined, patterns)
    reason = reason(state)

    Map.merge(tallies, %{
      sid: event.sid,
      seq: event.seq,
      span: event.span,
      at: DateTime.from_unix!(event.at, :microsecond),
      event: event.data.event,
      view: event.data[:view],
      component: event.data[:component],
      duration_us: event.duration,
      error: state.error,
      window_us: extra.window_us,
      total: tally(rows),
      tasks: Map.put(tallies.tasks, :started, extra.started),
      transactions: Map.put(tally(control), :failed, Enum.count(control, &failed?/1)),
      noise: tally(noise),
      groups: Enum.take(groups, @max_groups),
      groups_total: length(groups),
      settled: not state.running? and state.idle? and state.quiet?,
      overlapped: state.next? or state.already?,
      usable: reason == nil,
      reason: reason
    })
  end

  # A task of the event first: while the callback runs, its task's queries
  # carry the callback's span.
  defp bucket(query, event, mine, owned) do
    cond do
      ran_by?(query, mine.tasks) -> :tasks
      same_span?(query, event) -> :callback
      within?(query, mine.joined, mine.messages) -> :tasks
      MapSet.member?(owned, {query.sid, query.span}) -> :follow_up
      true -> :inferred
    end
  end

  defp tally(queries),
    do: %{
      count: length(queries),
      total_us: queries |> Enum.map(&(&1.duration || 0)) |> Enum.sum()
    }

  defp failed?(%Event{data: data}), do: match?({:error, _}, data[:result])

  defp groups(bucketed, joined, patterns) do
    bucketed
    |> Enum.group_by(
      fn {bucket, query} ->
        {bucket, QueryFrames.caller(query.data[:stacktrace] || [], patterns), preview(query),
         message_tag(joined[query.seq])}
      end,
      &elem(&1, 1)
    )
    |> Enum.map(fn {{bucket, caller, sql, message}, queries} ->
      Map.merge(tally(queries), %{bucket: bucket, caller: caller, sql: sql, message: message})
    end)
    |> Enum.sort_by(&{-&1.count, -&1.total_us, &1.bucket, &1.sql, &1.caller, &1.message})
  end

  defp message_tag(nil), do: nil
  defp message_tag(%Event{data: data}), do: data.message

  defp preview(%Event{data: %{sql: sql}}) when is_binary(sql),
    do: sql |> String.replace_invalid() |> Truncate.prefix(@sql_preview)

  defp preview(_query), do: nil

  # Why the counts must not be pinned: what a new read cannot fix first.
  defp reason(%{error: error}) when is_binary(error),
    do: "The event raised: fix the error, then trigger it again."

  # A crash right after the event looks as quiet as a page that is done.
  defp reason(%{exited?: true}),
    do:
      "The LiveView has exited (a crash, a navigation or a closed tab), so the count may be " <>
        "short: check recent_errors, then trigger the event again and keep the page open."

  defp reason(%{dropped?: true}),
    do:
      "The session dropped events, so the count may be short: reload the page and trigger " <>
        "the event alone."

  defp reason(%{trimmed?: true}),
    do: "Trimming reached this event's queries: reload the page and trigger the event again."

  defp reason(%{more?: true}),
    do: "More than 20 async tasks at once: the count may be short."

  defp reason(%{already?: true}),
    do:
      "A task was already running when the event started: wait for it, then trigger the " <>
        "event again."

  defp reason(%{next?: true}),
    do: "Another event ran before this one settled: trigger it alone."

  defp reason(%{running?: true}),
    do: "A task this event started is still running: read it again when done."

  defp reason(%{idle?: false}),
    do: "The LiveView is busy or has async tasks in flight: read it again when they are done."

  defp reason(%{unrecorded?: true}),
    do:
      "Message tracing has no record of the handle_async of a task this event started, so its " <>
        "queries may be missing: read it again, then reload the page and trigger the event alone."

  defp reason(%{polling?: true}),
    do:
      "The page keeps running on its own (a poll or steady broadcasts): trust only callback " <>
        "and tasks, or pause it and trigger the event again."

  defp reason(%{resumed?: true}),
    do:
      "Something ran after a silence: read again with a larger quiet_ms. If that never " <>
        "settles, the page polls: trust only callback and tasks."

  defp reason(%{quiet?: false}), do: "Not settled yet: read it again after quiet_ms."
  defp reason(_state), do: nil
end

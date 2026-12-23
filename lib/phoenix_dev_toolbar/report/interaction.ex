defmodule PhoenixDevToolbar.Report.Interaction do
  @moduledoc false
  # The queries one `handle_event` caused, behind `Report.interaction/2`
  # (ADR 13). Pure: events and sessions in, a map out, the clock and the
  # liveness of a pid injected.

  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.QueryFrames
  alias PhoenixDevToolbar.Session
  alias PhoenixDevToolbar.Truncate

  @sql_preview 160
  @max_groups 50
  @buckets [:callback, :tasks, :follow_up, :inferred]

  @type opts :: [
          event: String.t() | nil,
          quiet_ms: pos_integer(),
          now: integer(),
          alive?: (pid() -> boolean()),
          patterns: [QueryFrames.pattern()]
        ]

  @doc "The async tasks every `handle_event` of `events` started."
  @spec started_tasks([Event.t()]) :: [pid()]
  def started_tasks(events),
    do: events |> handle_events() |> Enum.flat_map(&tasks/1) |> Enum.uniq()

  @doc """
  `events` and `sessions` are those of one page. `:now` is in the events' unit
  (system time, microseconds). Nil without a matching `handle_event`.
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

    foreign =
      MapSet.new(Enum.flat_map(others, &tasks/1) ++ Map.get(event.data, :async_running, []))

    earlier = others |> Enum.filter(&({start(&1), &1.seq} < {start, event.seq})) |> pids_of()

    queries = for %Event{plugin: :ecto, kind: :query} = query <- events, do: query
    {mine, rest} = Enum.split_with(queries, &ran_by?(&1, own))

    bounds = %{
      next: next_start(others, start, event.seq),
      own_last: mine |> Enum.map(&start/1) |> Enum.max(fn -> nil end),
      quiet_us: quiet_us
    }

    {window, closed, latest} = events |> activity(event, start) |> walk(event.at, bounds)

    in_window = MapSet.new(window, & &1.seq)

    others_queries =
      Enum.filter(rest, fn query ->
        (MapSet.member?(in_window, query.seq) or same_span?(query, event)) and
          not ran_by?(query, foreign)
      end)

    counted = Enum.sort_by(mine ++ others_queries, & &1.seq)
    finish = Enum.max([latest | Enum.map(mine, & &1.at)])

    state = %{
      error: event.data[:error],
      dropped?: Enum.any?(sessions, &(&1.dropped > 0)),
      trimmed?: trim_reached?([event | window ++ counted], counted, queries, sessions, start),
      next?: closed == :next,
      earlier?: Enum.any?(window, &(&1.plugin == :ecto and ran_by?(&1, earlier))),
      running?: Enum.any?(own, Keyword.fetch!(opts, :alive?)),
      quiet?: Keyword.fetch!(opts, :now) - finish >= quiet_us
    }

    result(event, counted, events, state, Keyword.fetch!(opts, :patterns), %{
      window_us: max(finish - start, 0),
      started: MapSet.size(own)
    })
  end

  defp tasks(%Event{data: data}), do: Map.get(data, :async_pids, [])

  defp pids_of(events), do: events |> Enum.flat_map(&tasks/1) |> MapSet.new()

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

  # Callbacks, renders and queries of the page that started in or after the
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
  defp activity?(_event), do: false

  # `{items in the window, :open | :quiet | :next, latest end in it}`.
  defp walk(items, latest, bounds), do: walk(items, latest, bounds, [])

  defp walk([], latest, _bounds, acc), do: {acc, :open, latest}

  defp walk([item | rest], latest, bounds, acc) do
    at = start(item)

    cond do
      quiet_gap?(at, latest, bounds) -> {acc, :quiet, latest}
      is_integer(bounds.next) and at >= bounds.next -> {acc, :next, latest}
      true -> walk(rest, max(latest, item.at), bounds, [item | acc])
    end
  end

  # A silence longer than `quiet_ms`, unless the event's own tasks query later.
  defp quiet_gap?(at, latest, %{quiet_us: quiet_us, own_last: own_last}),
    do: at - latest > quiet_us and (own_last == nil or own_last < at)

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
    bucketed = Enum.map(rows, &{bucket(&1, event, own, owned), &1})
    by_bucket = Enum.group_by(bucketed, &elem(&1, 0), &elem(&1, 1))
    tallies = Map.new(@buckets, &{&1, tally(Map.get(by_bucket, &1, []))})
    groups = groups(bucketed, patterns)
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
      settled: not state.running? and state.quiet?,
      overlapped: state.next? or state.earlier?,
      usable: reason == nil,
      reason: reason
    })
  end

  # A task of the event first: while the callback runs, its task's queries
  # carry the callback's span.
  defp bucket(query, event, own, owned) do
    cond do
      ran_by?(query, own) -> :tasks
      same_span?(query, event) -> :callback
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

  defp groups(bucketed, patterns) do
    bucketed
    |> Enum.group_by(
      fn {bucket, query} ->
        {bucket, QueryFrames.caller(query.data[:stacktrace] || [], patterns), preview(query)}
      end,
      &elem(&1, 1)
    )
    |> Enum.map(fn {{bucket, caller, sql}, queries} ->
      Map.merge(tally(queries), %{bucket: bucket, caller: caller, sql: sql})
    end)
    |> Enum.sort_by(&{-&1.count, -&1.total_us, &1.bucket, &1.sql, &1.caller})
  end

  defp preview(%Event{data: %{sql: sql}}) when is_binary(sql),
    do: Truncate.prefix(sql, @sql_preview)

  defp preview(_query), do: nil

  # Why the counts must not be pinned: what a new read cannot fix first.
  defp reason(%{error: error}) when is_binary(error),
    do: "The event raised: fix the error, then trigger it again."

  defp reason(%{dropped?: true}),
    do:
      "The session dropped events, so the count may be short: reload the page and trigger " <>
        "the event alone."

  defp reason(%{trimmed?: true}),
    do: "Trimming reached this event's queries: reload the page and trigger the event again."

  defp reason(%{next?: true}),
    do: "Another event ran before this one settled: trigger it alone."

  defp reason(%{earlier?: true}),
    do: "A task of an earlier event was still running: wait for it, then trigger this one alone."

  defp reason(%{running?: true}),
    do: "A task this event started is still running: read it again when done."

  defp reason(%{quiet?: false}), do: "Not settled yet: read it again after quiet_ms."
  defp reason(_state), do: nil
end

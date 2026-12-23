defmodule PhoenixDevToolbar.Report.Messages do
  @moduledoc false
  # Which traced message (ADR 19) each query ran in. Pure, shared by
  # `Report`, `Report.Interaction` and the LiveView tab (ADR 13).
  #
  # A query belongs to a message when no callback or render owns its span, the
  # message's process ran it (or is the direct caller of the process that did)
  # and `[at - duration, at]` of the query lies in that of the message. At most
  # one message per query. A process handles one message at a time, so its
  # messages are sorted by start and searched with a binary search.

  alias PhoenixDevToolbar.Event

  # Both ends are on the same monotonic clock: the trace's timestamps plus the
  # time offset for a message, `System.system_time/1` for a query. A query's `at`
  # is read in its telemetry handler, after it ran and before the handler
  # returns, so its interval sits a little late of the real one: inside the
  # message at the start, and before the message's return at the end. Measured
  # on real messages, a query started at least 9 us after its message and ended
  # at least 3 us before it returned. What is left is the truncation to
  # microseconds, and no more: messages of a burst are about 2 us apart, and a
  # neighbour that was not recorded cannot claim its own query.
  @tolerance_us 2

  @doc "The tolerance of the containment, in microseconds."
  @spec tolerance_us() :: pos_integer()
  def tolerance_us, do: @tolerance_us

  @doc "The message events of `events`."
  @spec messages([Event.t()]) :: [Event.t()]
  def messages(events),
    do: for(%Event{plugin: :live_view_message, kind: :message} = event <- events, do: event)

  @doc """
  The message of each query that has one, by the query's `seq`. `events` are
  those of one page.
  """
  @spec join([Event.t()]) :: %{pos_integer() => Event.t()}
  def join(events), do: join(events, messages(events))

  defp join(_events, []), do: %{}

  defp join(events, messages) do
    by_pid =
      messages
      |> Enum.group_by(& &1.data.pid)
      |> Map.new(fn {pid, own} -> {pid, own |> Enum.sort_by(&start/1) |> List.to_tuple()} end)

    owned =
      for %Event{plugin: :live_view, kind: kind} = event <- events,
          kind in [:callback, :render],
          into: MapSet.new(),
          do: {event.sid, event.span}

    queries = for %Event{plugin: :ecto, kind: :query} = query <- events, do: query
    first = first_starts(queries)

    for query <- queries,
        not MapSet.member?(owned, {query.sid, query.span}),
        message = owner(query, by_pid, first),
        into: %{},
        do: {query.seq, message}
  end

  # The earliest query of each process: one that queried before a message
  # started was not started by it.
  defp first_starts(queries) do
    Enum.reduce(queries, %{}, fn
      %Event{data: %{pids: [pid | _]}} = query, acc ->
        Map.update(acc, pid, start(query), &min(&1, start(query)))

      _query, acc ->
        acc
    end)
  end

  # Run by the LiveView itself.
  defp owner(%Event{data: %{pids: [pid | _]}} = query, by_pid, _first)
       when is_map_key(by_pid, pid),
       do: containing(Map.fetch!(by_pid, pid), query)

  # A LiveView async task may run all through a message of the LiveView that
  # started it: never that message's.
  defp owner(%Event{data: %{live_async?: true}}, _by_pid, _first), do: nil

  # A direct child, such as a `Task.async` the message awaited. Deeper chains
  # may go through an async task, which cannot be told: left out.
  defp owner(%Event{data: %{pids: [child, pid | _]}} = query, by_pid, first)
       when is_map_key(by_pid, pid) do
    case containing(Map.fetch!(by_pid, pid), query) do
      nil -> nil
      message -> started_in(message, Map.fetch!(first, child))
    end
  end

  defp owner(_query, _by_pid, _first), do: nil

  defp started_in(message, first_query) do
    case first_query >= start(message) - @tolerance_us do
      true -> message
      false -> nil
    end
  end

  # The last message started at or before the query, or its neighbours (at the
  # boundary of two): the one holding it exactly, else within the tolerance.
  defp containing(messages, query) do
    size = tuple_size(messages)
    last = last_started(messages, start(query), 0, size - 1)

    candidates =
      for index <- [last, last - 1, last + 1], index in 0..(size - 1), do: elem(messages, index)

    Enum.find(candidates, &contains?(&1, query, 0)) ||
      Enum.find(candidates, &contains?(&1, query, @tolerance_us))
  end

  # The index of the last message whose start is <= `at`, -1 without one.
  defp last_started(_messages, _at, low, high) when low > high, do: high

  defp last_started(messages, at, low, high) do
    middle = div(low + high, 2)

    case start(elem(messages, middle)) <= at do
      true -> last_started(messages, at, middle + 1, high)
      false -> last_started(messages, at, low, middle - 1)
    end
  end

  defp contains?(message, query, tolerance),
    do: start(query) >= start(message) - tolerance and query.at <= message.at + tolerance

  defp start(%Event{at: at, duration: duration}), do: at - (duration || 0)
end

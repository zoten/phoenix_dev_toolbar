defmodule PhoenixDevToolbar.Panels.EctoTags do
  @moduledoc false
  # The `txn #n` and lock tags of the Ecto tab's query rows (ADR 08, ADR 20),
  # folded one event at a time: a row costs one map lookup and one parse of its
  # own SQL, never a re-fold of the page. The rules are those of
  # PhoenixDevToolbar.Transactions (which folds a whole page); only the locks of
  # one statement are asked of it. Also the two signals cheap enough for the
  # Queries view: how many transactions, and whether a query already shows a
  # lock problem. Bounded: one entry per process with a transaction open.

  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.QueryFrames
  alias PhoenixDevToolbar.Transactions

  @groups 200
  @lock_errors ["(deadlock_detected)", "(lock_not_available)", "(serialization_failure)"]

  @type tag :: %{txn: pos_integer() | nil, lock: map() | nil}
  @type t :: %{open: map(), count: non_neg_integer(), alert?: boolean()}

  @spec new() :: t()
  def new, do: %{open: %{}, count: 0, alert?: false}

  @spec add(t(), Event.t()) :: {t(), tag() | nil}
  def add(state, %Event{plugin: :ecto, kind: :query, seq: seq, data: data} = event)
      when is_map(data) do
    case QueryFrames.noise(data) do
      "check_repo_status" ->
        {state, nil}

      _counted ->
        lock = get_in(Transactions.index([event]), [seq, :lock])
        group = {event.sid, data[:pids] |> List.wrap() |> List.first(), data[:repo]}
        queued? = queued?(data[:times])
        error = error(data[:result])
        control = QueryFrames.transaction(data)
        {state, txn} = step(state, group, seq, control, queued?, error)
        {%{state | alert?: state.alert? or alert?(lock, queued?, error)}, tag(txn, lock)}
    end
  end

  def add(state, _event), do: {state, nil}

  defp tag(nil, nil), do: nil
  defp tag(txn, lock), do: %{txn: txn, lock: lock}

  defp step(state, group, seq, :begin, _queued?, nil),
    do: {count(open(state, group, {:txn, seq})), seq}

  defp step(state, group, _seq, :begin, _queued?, _error), do: {close(state, group), nil}

  defp step(state, group, seq, control, _queued?, _error) when control != nil do
    case state.open do
      %{^group => {:txn, txn}} -> {close(state, group), txn}
      # Its `begin` was not captured: the first statement seen names it.
      %{^group => {:orphan, first}} -> {count(close(state, group)), first}
      _none -> {count(state), seq}
    end
  end

  defp step(state, group, _seq, nil, true, _error), do: {close(state, group), nil}

  defp step(state, group, seq, nil, false, _error) do
    case state.open do
      %{^group => {:txn, txn}} -> {state, txn}
      %{^group => {:orphan, _first}} -> {state, nil}
      _none -> {open(state, group, {:orphan, seq}), nil}
    end
  end

  defp open(%{open: open} = state, group, value) when map_size(open) < @groups,
    do: %{state | open: Map.put(open, group, value)}

  # Past the cap (processes that died mid transaction): start over.
  defp open(state, group, value), do: %{state | open: %{group => value}}

  defp close(state, group), do: %{state | open: Map.delete(state.open, group)}

  defp count(state), do: %{state | count: state.count + 1}

  defp queued?(%{queue_time: queue}), do: is_integer(queue)
  defp queued?(_times), do: false

  defp error({:error, message}) when is_binary(message), do: message
  defp error({:error, _reason}), do: ""
  defp error(_result), do: nil

  # The database said so, or a lock asked for outside a transaction.
  defp alert?(_lock, _queued?, error) when is_binary(error),
    do: String.contains?(error, @lock_errors)

  defp alert?(%{spec: %{explicit: true, scope: scope}, result: :acquired}, true, _error),
    do: scope in [:row, :advisory_xact]

  defp alert?(_lock, _queued?, _error), do: false
end

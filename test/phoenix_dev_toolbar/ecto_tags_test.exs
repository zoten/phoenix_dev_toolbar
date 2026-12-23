defmodule PhoenixDevToolbar.EctoTagsTest do
  # The query rows' tags, one event at a time, agree with the whole page's fold.
  use ExUnit.Case, async: true

  import PhoenixDevToolbar.TxnEvents

  alias PhoenixDevToolbar.Panels.EctoTags
  alias PhoenixDevToolbar.Transactions

  defp fold(events) do
    Enum.map_reduce(events, EctoTags.new(), fn event, state ->
      {state, tag} = EctoTags.add(state, event)
      {{event.seq, tag && tag.txn}, state}
    end)
  end

  test "the same transaction per query as the fold of the whole page" do
    events = [
      query(1, :a, 0, "SELECT 1", queued: true),
      begin(2, :a, 1),
      begin(3, :b, 1),
      query(4, :a, 2, for_update("accounts"), params: [1]),
      query(5, :b, 2, "SELECT 1"),
      commit(6, :a, 3),
      rollback(7, :b, 4),
      begin(8, :a, 5),
      query(9, :a, 6, "SELECT 1"),
      query(10, :a, 7, "SELECT 1", queued: true),
      begin(11, :a, 8),
      begin(12, :a, 9),
      commit(13, :a, 10),
      begin(14, :a, 11, result: error("08006", "connection_failure"))
    ]

    index = Transactions.index(events)
    {tags, state} = fold(events)

    for {seq, txn} <- tags, do: assert({seq, txn} == {seq, index[seq].txn})
    assert state.count == length(Transactions.build(events).transactions)
  end

  test "an end whose begin was trimmed names the first statement seen" do
    {tags, state} =
      fold([query(1, :a, 0, "SELECT 1"), query(2, :a, 1, "SELECT 2"), commit(3, :a, 2)])

    assert [{1, nil}, {2, nil}, {3, 1}] = tags
    assert state.count == 1
  end

  test "a lock error, or a lock outside a transaction, raises the alert" do
    refute fold([query(1, :a, 0, for_update("accounts"))]) |> elem(1) |> Map.fetch!(:alert?)

    assert fold([query(1, :a, 0, for_update("accounts"), queued: true)])
           |> elem(1)
           |> Map.fetch!(:alert?)

    assert fold([query(1, :a, 0, "SELECT 1", result: error("40P01", "deadlock_detected"))])
           |> elem(1)
           |> Map.fetch!(:alert?)
  end
end

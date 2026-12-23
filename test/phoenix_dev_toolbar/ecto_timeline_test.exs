defmodule PhoenixDevToolbar.Panels.EctoTimelineTest do
  # The view model of the Transactions view (ADR 20) on hand written items, for
  # the fields a stored event cannot set on its own.
  use ExUnit.Case, async: true

  alias PhoenixDevToolbar.Panels.EctoTimeline

  @at ~U[2027-01-15 10:00:00.000000Z]

  defp at(us), do: DateTime.add(@at, us, :microsecond)

  defp lock(extra) do
    Map.merge(
      %{
        order: 1,
        seq: 2,
        mode: :for_update,
        explicit: true,
        scope: :row,
        tables: ["accounts"],
        rows: "[1]",
        option: nil,
        requested_us: 0,
        duration_us: 1_000,
        held_us: 9_000,
        released_by: nil,
        held_certain: true,
        result: :acquired,
        sql: "SELECT 1 FOR UPDATE"
      },
      extra
    )
  end

  defp statement(seq, end_us, extra \\ %{}) do
    Map.merge(
      %{
        seq: seq,
        at: at(end_us),
        duration_us: 1_000,
        sql: "SELECT 1",
        error: nil,
        transaction: nil
      },
      extra
    )
  end

  defp txn(extra) do
    Map.merge(
      %{
        seq: 1,
        outcome: :commit,
        partial: false,
        error: nil,
        error_kind: nil,
        at: @at,
        held_us: 10_000,
        sql_us: 2_000,
        idle_us: 8_000,
        longest_gap: nil,
        locks: [lock(%{})],
        findings: [],
        statements: [statement(2, 1_000), statement(3, 10_000, %{transaction: :commit})],
        retry_of: nil,
        origin: nil,
        caller: nil,
        callback: nil,
        event: nil,
        message: nil
      },
      extra
    )
  end

  defp card(extra) do
    [card] = EctoTimeline.build([txn(extra)], [], locks_only: false).cards
    card
  end

  defp only_lane(extra) do
    [lane] = card(extra).lanes
    lane
  end

  describe "a lock released before its transaction ended" do
    setup do
      statements = fn third ->
        [statement(2, 1_000), third, statement(4, 10_000, %{transaction: :commit})]
      end

      %{statements: statements}
    end

    test "by the error", %{statements: statements} do
      lane =
        only_lane(%{
          locks: [lock(%{held_us: 4_000, released_by: :error})],
          statements: statements.(statement(3, 5_000, %{error: "boom"}))
        })

      assert lane.status == "query 1.00 ms, then held 4.00 ms, released by the error"
      refute lane.arrow?
      assert lane.held_bar.width == 40.0
    end

    test "by a rollback to a savepoint, or an unlock" do
      status = fn why ->
        only_lane(%{locks: [lock(%{held_us: 4_000, released_by: why})]}).status
      end

      assert status.(:rollback_to_savepoint) =~ "released by a rollback to a savepoint"
      assert status.(:unlock) =~ "released by an unlock"
      refute status.(:transaction_end) =~ "released"
    end

    test "says likely when the events do not prove it" do
      lane =
        only_lane(%{locks: [lock(%{held_us: 4_000, released_by: :error, held_certain: false})]})

      assert lane.status =~ "likely released by the error"
      refute lane.arrow?

      lost = lock(%{released_by: :transaction_end, held_certain: false})
      assert only_lane(%{locks: [lost]}).status =~ "held up to 9.00 ms"
    end

    test "in an open transaction: no arrow, not 'so far'", %{statements: statements} do
      lane =
        only_lane(%{
          outcome: :open,
          locks: [lock(%{held_us: 4_000, released_by: :error})],
          statements: statements.(statement(3, 5_000, %{error: "boom"}))
        })

      refute lane.arrow?
      refute lane.status =~ "so far"
    end
  end

  test "open_for_us sets the span and the words" do
    card =
      card(%{
        outcome: :open,
        open_for_us: 40_000,
        statements: [statement(2, 1_000), statement(3, 10_000)]
      })

    assert card.span_us == 40_000
    assert card.held_text == "open for 40.0 ms"
    [lane] = card.lanes
    assert lane.arrow?
    assert lane.status == "query 1.00 ms, then held 39.0 ms so far"
    assert lane.held_bar.width == 97.5
  end

  test "a lock not known to be taken says try lock only for one" do
    assert only_lane(%{locks: [lock(%{result: :unknown, option: :try})]}).status =~ "(try lock)"
    refute only_lane(%{locks: [lock(%{result: :unknown})]}).status =~ "try lock"
  end

  test "locks not read: the note, not 'no locks'" do
    note = "Locks of this repo are not read."
    view = EctoTimeline.build([txn(%{locks: [], locks_note: note})], [], locks_only: false)

    assert [%{locks_note: ^note}] = view.cards
    assert view.no_findings_text == note
  end

  test "nothing wrong is said only when a lock was read" do
    assert EctoTimeline.build([txn(%{})], []).no_findings_text ==
             "Nothing found wrong with this page's locks."

    assert EctoTimeline.build([txn(%{locks: []})], []).no_findings_text ==
             "No locks read on this page."
  end

  test "the same letter is the same table and row, or the same query and params" do
    finding = %{
      kind: :opposite_order,
      certain: false,
      text: "x",
      seqs: [2, 12],
      transactions: [1, 11],
      count: 2
    }

    letters = fn one, two ->
      transactions = [
        txn(%{locks: [lock(one)]}),
        txn(%{seq: 11, locks: [lock(Map.put(two, :seq, 12))]})
      ]

      [%{figure: %{sides: sides}}] = EctoTimeline.build(transactions, [finding]).findings
      for side <- sides, lane <- side.lanes, do: lane.letter
    end

    # One row, asked for two ways.
    assert letters.(%{row: "id = 1"}, %{row: "id = 1", sql: "UPDATE x", rows: "[9, 1]"}) ==
             ["A", "A"]

    assert letters.(%{row: "id = 1"}, %{row: "id = 2", sql: "UPDATE x"}) == ["A", "B"]
    assert letters.(%{}, %{}) == ["A", "A"]
    assert letters.(%{rows: "[REDACTED]"}, %{rows: "[REDACTED]"}) == [nil, nil]
    assert letters.(%{option: :skip_locked}, %{option: :skip_locked}) == [nil, nil]
  end
end

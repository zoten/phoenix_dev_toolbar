defmodule PhoenixDevToolbar.EctoTransactionsPanelTest do
  # The Ecto tab's Transactions view (ADR 08, ADR 20) through the panel, on
  # stored events. The Store owns named ETS tables shared by the whole node.
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest
  import PhoenixDevToolbar.EnvHelpers, only: [put_app_env: 2]
  import PhoenixDevToolbar.PageHelpers
  import PhoenixDevToolbar.ProcessHelpers
  import PhoenixDevToolbar.ReportFixtures, only: [session: 2]
  import PhoenixDevToolbar.TxnEvents

  alias PhoenixDevToolbar.Notify
  alias PhoenixDevToolbar.Panel
  alias PhoenixDevToolbar.Panels
  alias PhoenixDevToolbar.Session
  alias PhoenixDevToolbar.Store

  setup do
    Store.reset()
    on_exit(&Store.reset/0)
    %{page: session(:request, path: "/transfer")}
  end

  # The Store numbers events itself: they are inserted in the order given.
  defp store(session, events) do
    Enum.each(events, fn event ->
      data = Map.merge(%{source: "accounts", caller?: false}, event.data)
      :ok = Store.insert(session.sid, %{event | sid: nil, data: data})
    end)
  end

  defp seqs(session), do: session.sid |> Store.events() |> Enum.map(& &1.seq)

  defp transactions_view(session) do
    panel = open_panel(session.sid)
    show_transactions(panel)
    panel
  end

  defp show_transactions(panel),
    do: panel |> element("#pdt-ecto-tab-transactions") |> render_click()

  defp card(seq), do: "#pdt-txn-#{seq}"
  defp lane(seq, order), do: "#pdt-txn-#{seq}-lock-#{order}"

  defp values(panel, selector, name), do: attribute(panel, selector, name)

  # The `--l` and `--w` of an element's bar, as numbers.
  defp position(panel, selector) do
    [style] = values(panel, selector, "style")

    for part <- String.split(style, ";", trim: true), into: %{} do
      [name, value] = String.split(part, ":")
      {value, ""} = Float.parse(value)
      {name, value}
    end
  end

  # begin, lock account 1 (2 ms), 7 ms of silence, lock account 2 (1 ms),
  # commit: 20 ms held.
  defp transfer(who, first, second, at, table \\ "accounts") do
    [
      begin(1, who, at),
      query(2, who, at + 3, for_update(table), params: [first], took: 2, at: 5),
      query(3, who, at + 11, for_update(table), params: [second], at: 6),
      commit(4, who, at + 20)
    ]
  end

  test "no transaction yet: says so, and what is not seen", %{page: page} do
    panel = transactions_view(page)

    assert has_element?(panel, "#pdt-txn-empty", "background jobs")
    assert has_element?(panel, "#pdt-txn-empty", "other nodes")
    assert has_element?(panel, "#pdt-txn-empty", "foreign key")
    assert has_element?(panel, "#pdt-txn-tab-count", "0")
    refute has_element?(panel, "#pdt-txn-tab-warn")
  end

  test "Queries is shown first and the Transactions view is not read", %{page: page} do
    store(page, transfer(:a, 1, 2, 0))
    panel = open_panel(page.sid)

    assert has_element?(panel, "#pdt-ecto-tab-queries[aria-selected=true]")
    assert has_element?(panel, "#pdt-ecto-transactions[hidden]")
    assert has_element?(panel, "#pdt-txn-tab-count", "1")
    refute has_element?(panel, "#pdt-txn-cards")
  end

  test "a card's lanes in order, with their times and positions", %{page: page} do
    store(page, transfer(:a, 1, 2, 0))
    [begin | _] = seqs(page)
    panel = transactions_view(page)

    assert has_element?(
             panel,
             card(begin) <>
               "[data-pdt-row=transaction][data-pdt-outcome=commit]" <>
               "[data-pdt-held-us='20000'][data-pdt-locks='2']",
             "committed"
           )

    assert has_element?(panel, card(begin) <> "[data-pdt-idle-us='16000']")

    assert values(panel, "[data-pdt-row=lock]", "id") ==
             ["pdt-txn-#{begin}-lock-1", "pdt-txn-#{begin}-lock-2"]

    assert has_element?(
             panel,
             lane(begin, 1) <>
               "[data-pdt-mode=for_update][data-pdt-table=accounts][data-pdt-result=acquired]" <>
               "[data-pdt-requested-us='1000'][data-pdt-held-us='17000']",
             "id = 1"
           )

    assert has_element?(panel, lane(begin, 1), "FOR UPDATE")
    assert has_element?(panel, lane(begin, 1), "query 2.00 ms, then held 17.0 ms")

    # 20 ms axis: the lock query from 1 to 3 ms, then held to the end.
    assert position(panel, lane(begin, 1) <> " [data-pdt-bar=asking]") ==
             %{"--l" => 5.0, "--w" => 10.0}

    assert position(panel, lane(begin, 1) <> " [data-pdt-bar=held]") ==
             %{"--l" => 15.0, "--w" => 85.0}

    assert position(panel, lane(begin, 2) <> " [data-pdt-bar=asking]") ==
             %{"--l" => 50.0, "--w" => 5.0}

    [_, first_query | _] = seqs(page)

    assert position(panel, "#pdt-txn-#{begin}-query-#{first_query}") ==
             %{"--l" => 5.0, "--w" => 10.0}
  end

  test "a silence of 100 ms or more is drawn and written", %{page: page} do
    store(page, [
      begin(1, :a, 0),
      query(2, :a, 1, for_update("accounts"), params: [1]),
      query(3, :a, 204, "SELECT 1"),
      commit(4, :a, 205)
    ])

    [begin | _] = seqs(page)
    panel = transactions_view(page)

    assert has_element?(
             panel,
             "#pdt-txn-#{begin}-gap[data-pdt-gap-us='202000']",
             "202.0 ms no SQL"
           )

    assert has_element?(
             panel,
             "#pdt-lock-finding-1[data-pdt-kind=held_idle][data-pdt-certain=true]"
           )

    assert has_element?(panel, "#pdt-txn-tab-warn")
  end

  test "every outcome is written, and unknown times are not drawn as zero", %{page: page} do
    store(page, [
      begin(1, :rolled, 0),
      query(2, :rolled, 1, for_update("accounts"),
        params: [1],
        result: error("55P03", "lock_not_available")
      ),
      rollback(3, :rolled, 2),
      begin(4, :open, 10),
      query(5, :open, 11, for_update("accounts"), params: [2]),
      begin(6, :lost, 20),
      query(7, :lost, 21, for_update("accounts"), params: [3]),
      query(8, :lost, 30, "SELECT 1", queued: true),
      query(9, :partial, 40, for_update("accounts"), params: [4]),
      commit(10, :partial, 41)
    ])

    [rolled, _, _, open, _, lost, _, _, partial, _] = seqs(page)
    panel = transactions_view(page)

    assert has_element?(panel, card(rolled) <> "[data-pdt-outcome=rollback]", "rolled back")
    assert has_element?(panel, card(rolled), "55P03")
    assert has_element?(panel, lane(rolled, 1) <> "[data-pdt-result=failed]", "failed after")
    refute has_element?(panel, lane(rolled, 1) <> " [data-pdt-bar=held]")

    assert has_element?(panel, card(open) <> "[data-pdt-outcome=open]", "still open")
    assert has_element?(panel, lane(open, 1), "so far")
    assert has_element?(panel, lane(open, 1) <> " .pdt-arrow")

    assert has_element?(panel, card(lost) <> "[data-pdt-outcome=lost]", "connection lost")
    assert has_element?(panel, lane(lost, 1), "at least")

    assert has_element?(panel, card(partial), "start trimmed")
    assert has_element?(panel, card(partial), "held unknown")
    refute has_element?(panel, card(partial) <> "[data-pdt-held-us]")
    refute has_element?(panel, card(partial) <> " .pdt-axis")
    refute has_element?(panel, card(partial) <> " [data-pdt-bar]")
    refute has_element?(panel, lane(partial, 1) <> "[data-pdt-requested-us]")
    assert has_element?(panel, lane(partial, 1), "asked at an unknown time")
  end

  test "modes, options and results are written", %{page: page} do
    store(page, [
      begin(1, :a, 0),
      query(2, :a, 1, ~s|UPDATE "accounts" SET "balance" = 1|, at: 1),
      query(3, :a, 2, for_update("accounts") <> " NOWAIT", params: [1]),
      query(4, :a, 3, for_update("accounts") <> " SKIP LOCKED", result: {:ok, 0}),
      query(5, :a, 4, "SELECT pg_advisory_lock($1)", params: [7]),
      commit(6, :a, 5)
    ])

    [begin | _] = seqs(page)
    panel = transactions_view(page)

    assert has_element?(panel, lane(begin, 1) <> "[data-pdt-mode=write]", "write lock (UPDATE)")
    assert has_element?(panel, lane(begin, 1) <> " .pdt-lane__mode--implied")
    assert has_element?(panel, lane(begin, 1) <> " .pdt-bar--implied")
    assert has_element?(panel, lane(begin, 2), "nowait")
    assert has_element?(panel, lane(begin, 3) <> "[data-pdt-result=none]", "skip locked")
    assert has_element?(panel, lane(begin, 3), "no rows")
    refute has_element?(panel, lane(begin, 3) <> " [data-pdt-bar=held]")
    assert has_element?(panel, lane(begin, 4), "advisory lock (exclusive)")
    assert has_element?(panel, lane(begin, 4), "session scope: outlives the transaction")
    assert has_element?(panel, lane(begin, 4), "not released")
    assert has_element?(panel, lane(begin, 4) <> " .pdt-arrow")

    assert has_element?(panel, "[data-pdt-kind=session_advisory]")
  end

  test "a statement waiting outside any transaction is the other side", %{page: page} do
    store(page, [
      begin(1, :holder, 0),
      query(2, :holder, 2, for_update("accounts"), params: [1]),
      commit(3, :holder, 200),
      query(4, :waiter, 201, for_update("accounts"), params: [1], took: 190, queued: true)
    ])

    [holder, _, _, waited] = seqs(page)
    panel = transactions_view(page)

    # Finding 1 is the FOR UPDATE outside a transaction itself.
    assert has_element?(panel, "#pdt-figure-2-side-#{waited}", "query ##{waited}")

    assert has_element?(
             panel,
             "#pdt-figure-2-#{waited}-lock-1",
             "released as soon as it ended"
           )

    assert has_element?(panel, "#pdt-figure-2-side-#{holder}")
  end

  test "60 locks: 12 lanes, then up to 50", %{page: page} do
    locks =
      for n <- 1..60,
          do: query(n + 1, :a, n * 2, for_update("accounts"), params: [n])

    store(page, Enum.concat([[begin(1, :a, 0)], locks, [commit(62, :a, 130)]]))
    [begin | _] = seqs(page)
    panel = transactions_view(page)

    lanes = fn -> length(values(panel, "[data-pdt-row=lock]", "id")) end
    assert has_element?(panel, card(begin) <> "[data-pdt-locks='60']", "and 48 more locks")
    assert lanes.() == 12

    panel |> element("#pdt-txn-#{begin}-lanes") |> render_click()
    assert lanes.() == 50
    assert has_element?(panel, card(begin), "and 10 more locks")

    panel |> element("#pdt-txn-#{begin}-lanes") |> render_click()
    assert lanes.() == 12
  end

  test "sorted newest, longest or most idle; a toggle for those with locks", %{page: page} do
    store(page, [
      begin(1, :a, 0),
      query(2, :a, 1, for_update("accounts"), params: [1]),
      commit(3, :a, 400),
      begin(4, :a, 500),
      query(5, :a, 501, for_update("accounts"), params: [1]),
      query(6, :a, 900, "SELECT 1", took: 398),
      commit(7, :a, 1000),
      begin(8, :a, 1100),
      query(9, :a, 1101, "SELECT 1"),
      commit(10, :a, 1102)
    ])

    [idle, _, _, long, _, _, _, plain, _, _] = seqs(page)
    panel = transactions_view(page)
    order = fn -> values(panel, "[data-pdt-row=transaction]", "data-pdt-txn") end
    ids = fn list -> Enum.map(list, &to_string/1) end

    assert has_element?(panel, "#pdt-txn-locks-only[aria-pressed=true]", "with locks (2)")
    assert order.() == ids.([long, idle])

    panel |> element("#pdt-txn-locks-only") |> render_click()
    assert order.() == ids.([plain, long, idle])

    panel |> element("#pdt-txn-sort-longest") |> render_click()
    assert order.() == ids.([long, idle, plain])

    panel |> element("#pdt-txn-sort-idle") |> render_click()
    assert order.() == ids.([idle, long, plain])
    assert has_element?(panel, "#pdt-txn-sort-idle[aria-pressed=true]")
  end

  test "two sides of an opposite order on one axis, their locks lettered", %{page: page} do
    store(page, transfer(:a, 1, 2, 0) ++ transfer(:b, 2, 1, 5))
    [a, _, _, _, b | _] = seqs(page)
    panel = transactions_view(page)

    assert has_element?(panel, "#pdt-lock-finding-1[data-pdt-kind=opposite_order]", "likely")
    assert has_element?(panel, "#pdt-figure-1[data-pdt-shared=true]")

    letters = fn txn ->
      values(panel, "#pdt-figure-1-side-#{txn} [data-pdt-figure-lock]", "data-pdt-letter")
    end

    assert letters.(a) == ["A", "B"]
    assert letters.(b) == ["B", "A"]

    # One axis of 25 ms: b starts 5 ms after a.
    assert position(panel, "#pdt-figure-1-side-#{a} > div.pdt-line .pdt-bar--life") ==
             %{"--l" => 0.0, "--w" => 80.0}

    assert position(panel, "#pdt-figure-1-side-#{b} > div.pdt-line .pdt-bar--life") ==
             %{"--l" => 20.0, "--w" => 80.0}
  end

  test "far apart, each side is drawn from its own start, and says so", %{page: page} do
    store(page, transfer(:a, 1, 2, 0) ++ transfer(:b, 2, 1, 5_000))
    [a, _, _, _, b | _] = seqs(page)
    panel = transactions_view(page)

    assert has_element?(panel, "#pdt-figure-1[data-pdt-shared=false]")
    assert has_element?(panel, "#pdt-figure-note-1", "did not run at the same time")

    for seq <- [a, b] do
      life = position(panel, "#pdt-figure-1-side-#{seq} > div.pdt-line .pdt-bar--life")
      assert life["--l"] < 0.001
    end
  end

  test "a wait: the waiter's query spans the hold and ends where it ends", %{page: page} do
    store(page, [
      begin(1, :holder, 0),
      query(2, :holder, 2, for_update("accounts"), params: [1]),
      begin(3, :waiter, 10),
      commit(4, :holder, 200),
      query(5, :waiter, 201, for_update("accounts"), params: [1], took: 190),
      commit(6, :waiter, 210)
    ])

    [holder, _, waiter, _, waited, _] = seqs(page)
    panel = transactions_view(page)

    assert has_element?(
             panel,
             "#pdt-lock-finding-1[data-pdt-kind=waited][data-pdt-certain=false]"
           )

    assert values(panel, "#pdt-figure-1 [data-pdt-figure-txn]", "data-pdt-figure-txn") ==
             Enum.map([waiter, holder], &to_string/1)

    assert has_element?(panel, "#pdt-figure-1", "##{holder} ends")
    assert has_element?(panel, "#pdt-figure-1-#{waiter}-lock-1[data-pdt-figure-lock='#{waited}']")
    assert has_element?(panel, "#pdt-figure-1-#{waiter}-lock-1", "likely waited")
    assert has_element?(panel, lane(waiter, 1), "likely waited")
  end

  test "a database error names the victim only: the other side is said to be likely",
       %{page: page} do
    store(page, [
      begin(1, :a, 0),
      query(2, :a, 1, for_update("accounts"), params: [1]),
      begin(3, :b, 2),
      query(4, :b, 3, for_update("accounts"), params: [2]),
      query(5, :a, 1000, for_update("accounts"),
        params: [2],
        took: 990,
        result: error("40P01", "deadlock_detected")
      ),
      rollback(6, :a, 1001),
      query(7, :b, 1002, for_update("accounts"), params: [1], took: 980),
      commit(8, :b, 1003)
    ])

    [a, _, b | _] = seqs(page)
    panel = transactions_view(page)

    assert has_element?(panel, "#pdt-lock-finding-1[data-pdt-kind=deadlock].pdt-finding--error")
    assert has_element?(panel, "#pdt-figure-1", "##{b} is likely the other side")
    assert has_element?(panel, "#pdt-figure-1-#{a}-lock-2", "deadlock victim")
    assert has_element?(panel, "#pdt-figure-1-#{a}-lock-2 .pdt-mark--error")
    refute has_element?(panel, "#pdt-figure-1-#{a}-lock-1 .pdt-mark--error")
    # The opposite order of the same two shares the figure.
    assert has_element?(panel, "[data-pdt-kind=opposite_order]", "figure of finding 1")
  end

  # a holds 1 and asks 2 (the victim, its query failing from 10 to 1000 ms
  # after `at`), b holds 2 and asks 1.
  defp deadlock(at) do
    [
      begin(1, :a, at),
      query(2, :a, at + 1, for_update("accounts"), params: [1]),
      begin(3, :b, at + 2),
      query(4, :b, at + 3, for_update("accounts"), params: [2]),
      query(5, :a, at + 1000, for_update("accounts"),
        params: [2],
        took: 990,
        result: error("40P01", "deadlock_detected")
      ),
      rollback(6, :a, at + 1001),
      query(7, :b, at + 1002, for_update("accounts"), params: [1], took: 980),
      commit(8, :b, at + 1003)
    ]
  end

  defp figure_sides(panel, n),
    do: values(panel, "#pdt-figure-#{n} [data-pdt-figure-txn]", "data-pdt-figure-txn")

  test "the other side of a deadlock ran while the victim waited, not earlier",
       %{page: page} do
    store(page, transfer(:e, 2, 1, 0) ++ deadlock(5_000))
    [e, _, _, _, a, _, b | _] = seqs(page)
    panel = transactions_view(page)

    assert has_element?(panel, "#pdt-lock-finding-1[data-pdt-kind=deadlock]")
    assert figure_sides(panel, 1) == Enum.map([a, b], &to_string/1)
    assert has_element?(panel, "#pdt-figure-1", "##{b} is likely the other side")
    refute has_element?(panel, "#pdt-figure-1", "##{e}")
  end

  test "no captured transaction can be the other side: the victim alone", %{page: page} do
    store(page, [
      begin(1, :a, 0),
      query(2, :a, 1, for_update("accounts"), params: [1]),
      query(3, :a, 1000, for_update("accounts"),
        params: [2],
        took: 990,
        result: error("40P01", "deadlock_detected")
      ),
      rollback(4, :a, 1001)
    ])

    [a | _] = seqs(page)
    panel = transactions_view(page)

    assert figure_sides(panel, 1) == [to_string(a)]
    assert has_element?(panel, "#pdt-figure-1", "the other side was not captured")
  end

  test "more than one candidate: one of them", %{page: page} do
    share = for_update("accounts") <> " FOR SHARE"

    [first, second, third, _b_lock, asks, rolled, _b_asks, done] = deadlock(0)

    store(page, [
      first,
      begin(9, :c, 1),
      query(10, :c, 1.5, share, params: [2]),
      commit(11, :c, 500),
      second,
      third,
      query(4, :b, 3, share, params: [2]),
      asks,
      rolled,
      query(7, :b, 1002, share, params: [1], took: 980),
      done
    ])

    panel = transactions_view(page)

    assert length(figure_sides(panel, 1)) == 3
    assert has_element?(panel, "#pdt-figure-1", "one of")
  end

  test "a wait outside a transaction: the pool wait is not lock wait", %{page: page} do
    store(page, [
      begin(1, :holder, 0),
      query(2, :holder, 2, for_update("accounts"), params: [1]),
      commit(3, :holder, 200),
      query(4, :waiter, 201, for_update("accounts"), params: [1], took: 190, queue: 100)
    ])

    [_, _, _, waited] = seqs(page)
    panel = transactions_view(page)

    assert has_element?(panel, "#pdt-figure-2-#{waited}-lock-1", "query 90.0 ms")
    # Asked at 111 ms of the 201 drawn, not at 11.
    assert position(panel, "#pdt-figure-2-#{waited}-lock-1 [data-pdt-bar=asking]")["--l"] > 50
  end

  test "rows that cannot be compared get no letter", %{page: page} do
    hidden = [preview: "[REDACTED]", explain: {:no, :redacted}]

    crossing = fn who, one, two, at ->
      [
        begin(1, who, at),
        query(2, who, at + 3, for_update(one), hidden),
        query(3, who, at + 11, for_update(two), hidden),
        commit(4, who, at + 20)
      ]
    end

    store(page, crossing.(:a, "accounts", "orders", 0) ++ crossing.(:b, "orders", "accounts", 5))
    panel = transactions_view(page)

    assert has_element?(panel, "#pdt-figure-1 [data-pdt-figure-lock]")
    refute has_element?(panel, "#pdt-figure-1 [data-pdt-letter]")
  end

  test "each asked-at time says which axis it is on", %{page: page} do
    store(page, transfer(:a, 1, 2, 0) ++ transfer(:b, 2, 1, 5))
    [a, _, _, _, b | _] = seqs(page)
    panel = transactions_view(page)

    assert has_element?(panel, "#pdt-figure-1-#{b}-lock-1", "asked at 6.00 ms on this axis")
    assert has_element?(panel, lane(b, 1), "asked at 1.00 ms after its begin")
    assert has_element?(panel, "#pdt-figure-1-#{a}-lock-1", "on this axis")
  end

  test "figures of the first two findings open, the others behind a button", %{page: page} do
    store(
      page,
      transfer(:a, 1, 2, 0) ++
        transfer(:b, 2, 1, 5) ++
        transfer(:c, 3, 4, 100, "orders") ++
        transfer(:d, 4, 3, 105, "orders") ++
        transfer(:e, 5, 6, 200, "items") ++
        transfer(:f, 6, 5, 205, "items")
    )

    panel = transactions_view(page)
    figures = fn -> length(values(panel, ".pdt-figure", "id")) end

    assert figures.() == 2
    assert has_element?(panel, "#pdt-figure-toggle-3[aria-expanded=false]", "show the two")

    panel |> element("#pdt-figure-toggle-3") |> render_click()
    assert has_element?(panel, "#pdt-figure-3")
    assert has_element?(panel, "#pdt-figure-toggle-3[aria-expanded=true]", "hide the two")

    panel |> element("#pdt-figure-toggle-3") |> render_click()
    assert figures.() == 2
  end

  test "lanes are one tab stop each, arrows move inside", %{page: page} do
    store(page, transfer(:a, 1, 2, 0))
    [begin | _] = seqs(page)
    panel = transactions_view(page)
    card = card(begin)

    assert values(panel, card <> " .pdt-sql-lane [data-pdt-rove-item]", "tabindex") == [
             "0",
             "-1",
             "-1"
           ]

    assert values(panel, card <> " [data-pdt-row=lock]", "tabindex") == ["0", "-1"]
    assert has_element?(panel, card <> " [data-pdt-rove] > [data-pdt-row=lock]")
  end

  test "the legend says what each bar is", %{page: page} do
    store(page, transfer(:a, 1, 2, 0))
    panel = transactions_view(page)

    assert has_element?(panel, "#pdt-txn-legend", "asking (query running, may include waiting)")
    assert has_element?(panel, "#pdt-txn-legend", "held by a write (UPDATE, DELETE, upsert)")
  end

  test "bars too short to tell apart: says so", %{page: page} do
    store(page, [
      begin(1, :a, 0),
      query(2, :a, 1, "SELECT 1", took: 0.01),
      query(3, :a, 1.02, "SELECT 1", took: 0.01),
      commit(4, :a, 900)
    ])

    panel = transactions_view(page)

    assert has_element?(panel, ".pdt-card", "too short to show at this scale")
  end

  test "no lock read: not 'nothing wrong'", %{page: page} do
    store(page, [begin(1, :a, 0), query(2, :a, 1, "SELECT 1"), commit(3, :a, 2)])
    panel = transactions_view(page)

    assert has_element?(panel, "#pdt-lock-findings-none", "No locks read on this page.")
    refute has_element?(panel, "#pdt-lock-findings-none", "Nothing found wrong")
  end

  test "Check other pages does not repeat what only this page has", %{page: page} do
    store(page, transfer(:a, 1, 2, 0) ++ transfer(:b, 2, 1, 5))
    panel = transactions_view(page)

    panel |> element("#pdt-conflicts-check") |> render_click()
    render_async(panel)

    refute has_element?(panel, "#pdt-conflicts-list")
    assert has_element?(panel, "#pdt-conflicts", "none involves another page")
  end

  test "back on Queries the view is dropped, the warn mark stays", %{page: page} do
    store(page, transfer(:a, 1, 2, 0) ++ transfer(:b, 2, 1, 5))
    panel = transactions_view(page)

    panel |> element("#pdt-ecto-tab-queries") |> render_click()

    assert has_element?(panel, "#pdt-txn-tab-warn")
    assert has_element?(panel, "#pdt-txn-tab-count", "2")
    refute has_element?(panel, "#pdt-txn-cards")
  end

  test "a lane and a statement go to their query row, a row back to its transaction",
       %{page: page} do
    store(page, transfer(:a, 1, 2, 0))
    [begin, first, second, _commit] = seqs(page)
    panel = transactions_view(page)

    panel |> element(lane(begin, 1)) |> render_click()

    assert_push_event(panel, "pdt:reveal", %{id: id})
    assert id == "pdt-query-#{first}"
    assert has_element?(panel, "#pdt-ecto-tab-queries[aria-selected=true]")
    assert has_element?(panel, "#pdt-query-#{first}[data-pdt-target].pdt-target")

    show_transactions(panel)
    panel |> element("#pdt-txn-#{begin}-query-#{second}") |> render_click()
    assert has_element?(panel, "#pdt-query-#{second}[data-pdt-target]")
    refute has_element?(panel, "#pdt-query-#{first}[data-pdt-target]")

    assert has_element?(
             panel,
             "#pdt-query-#{first}[data-pdt-txn='#{begin}'][data-pdt-lock=for_update]",
             "lock: FOR UPDATE"
           )

    panel |> element("#pdt-txn-link-#{first}", "txn ##{begin}") |> render_click()

    assert_push_event(panel, "pdt:reveal", %{id: "pdt-txn-" <> _})
    assert has_element?(panel, "#pdt-ecto-tab-transactions[aria-selected=true]")
    assert has_element?(panel, card(begin) <> "[data-pdt-target]")
  end

  test "a row the filter hides is not silently missed", %{page: page} do
    store(page, transfer(:a, 1, 2, 0))
    [begin, first | _] = seqs(page)
    panel = open_panel(page.sid)

    panel
    |> element("#pdt-filter-" <> Base.url_encode64("source:accounts", padding: false))
    |> render_click()

    refute has_element?(panel, "#pdt-query-#{first}")
    show_transactions(panel)
    panel |> element(lane(begin, 1)) |> render_click()

    assert has_element?(panel, "#pdt-ecto-notice", "hidden by the filter")
    panel |> element("#pdt-show-hidden") |> render_click()

    assert has_element?(panel, "#pdt-query-#{first}[data-pdt-target]")
    refute has_element?(panel, "#pdt-ecto-notice")
  end

  test "new queries re-read the view on the throttle, never losing the last",
       %{page: page} do
    put_app_env(:txn_refresh_ms, 3_600_000)
    store(page, transfer(:a, 1, 2, 0))
    panel = transactions_view(page)

    store(page, transfer(:a, 1, 2, 100))
    Notify.event(page.sid)
    flush(panel)

    cards = fn -> length(values(panel, "[data-pdt-row=transaction]", "id")) end
    assert cards.() == 1

    # The scheduled read, delivered now instead of in an hour.
    Panel.send_now(panel.pid, Panels.Ecto, "pdt-panel-ecto", :txn_refresh)
    render(panel)
    assert cards.() == 2
  end

  test "live navigation starts the view over", %{page: page} do
    transport = idle_process()
    live = live_session(page.sid, transport)
    store(live, transfer(:a, 1, 2, 0))
    panel = transactions_view(page)

    panel |> element("#pdt-txn-sort-idle") |> render_click()
    panel |> element("#pdt-conflicts-check") |> render_click()
    render_async(panel)
    assert has_element?(panel, "#pdt-conflicts", "Read at")

    next = live_session(live.sid, transport)
    Notify.session(next)
    _ = render(panel)

    assert has_element?(panel, "#pdt-txn-empty")
    assert has_element?(panel, "#pdt-txn-tab-count", "0")
    refute has_element?(panel, "#pdt-conflicts", "Read at")

    store(next, transfer(:a, 1, 2, 0))
    Notify.event(next.sid)
    flush(panel)
    assert has_element?(panel, "#pdt-txn-sort-newest[aria-pressed=true]")
  end

  test "Check other pages: conflicts of this page first, with links to the others",
       %{page: page} do
    other = session(:request, path: "/refund")
    third = session(:request, path: "/audit")
    fourth = session(:request, path: "/report")
    store(page, transfer(:a, 1, 2, 0))
    store(other, transfer(:b, 2, 1, 1_000))
    store(third, transfer(:c, 3, 4, 2_000, "orders"))
    store(fourth, transfer(:d, 4, 3, 3_000, "orders"))
    panel = transactions_view(page)

    refute has_element?(panel, "#pdt-conflicts-list")
    panel |> element("#pdt-conflicts-check") |> render_click()
    render_async(panel)

    assert has_element?(panel, "#pdt-conflict-1[data-pdt-mine=true]", "/refund")
    assert has_element?(panel, "#pdt-conflict-2[data-pdt-mine=false]", "/audit")
    assert has_element?(panel, "#pdt-conflict-1 a[href='panel?sid=#{other.sid}'][target=_blank]")
    refute has_element?(panel, "#pdt-conflict-1 a[href='panel?sid=#{page.sid}']")
    assert has_element?(panel, "#pdt-conflicts", "Read at")
    refute has_element?(panel, "#pdt-conflicts-check[disabled]")
  end

  test "one read at a time, cancelled when the page changes", %{page: page} do
    test = self()

    put_app_env(:lock_conflicts_reader, fn _opts ->
      send(test, {:reading, self()})

      receive do
        :go -> []
      end
    end)

    transport = idle_process()
    live = live_session(page.sid, transport)
    panel = transactions_view(page)

    panel |> element("#pdt-conflicts-check") |> render_click()
    assert_receive {:reading, reader}
    assert has_element?(panel, "#pdt-conflicts-check[disabled][aria-busy=true]")
    render_click(with_target(panel, "#pdt-ecto"), "check_pages", %{})
    refute_received {:reading, _second}

    ref = Process.monitor(reader)
    Notify.session(live_session(live.sid, transport))
    _ = render(panel)

    assert_receive {:DOWN, ^ref, :process, ^reader, _}
    refute has_element?(panel, "#pdt-conflicts-check[disabled]")
  end

  test "stale or malformed events are ignored", %{page: page} do
    store(page, transfer(:a, 1, 2, 0))
    panel = transactions_view(page)
    target = with_target(panel, "#pdt-ecto")

    for {event, params} <- [
          {"ecto_tab", %{"tab" => "nope"}},
          {"txn_sort", %{"sort" => %{}}},
          {"txn_lanes", %{"seq" => "999999"}},
          {"goto_query", %{"seq" => "x"}},
          {"goto_txn", %{}},
          {"show_hidden", %{}}
        ] do
      render_click(target, event, params)
    end

    assert has_element?(panel, "#pdt-txn-cards")
    render_click(target, "goto_txn", %{"seq" => "999999"})
    assert has_element?(panel, "#pdt-ecto-notice", "no longer stored")
  end

  defp live_session(parent, transport) do
    Store.new_session(
      Session.new(:live_view, parent: parent, owner: idle_process(), transport: transport)
    )
  end
end

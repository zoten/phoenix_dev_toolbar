defmodule PhoenixDevToolbar.Panels.Ecto do
  @moduledoc false
  # The Ecto tab (ADR 05, ADR 08): the page's queries, oldest first, with the
  # N+1 groups detected above them. Rows from a group's threshold on are tagged.
  # A SELECT with captured params has an EXPLAIN button: the browser sends only
  # its seq, the query is read back from the Store (this page's sids only) and
  # explained in start_async, one at a time; the plan replaces the row.
  # Export (EctoExport): Download is a same-origin link the plug answers; Copy
  # pushes the JSON to the PdtExport hook, built in start_async since a full
  # export may run EXPLAINs. One EXPLAIN or copy at a time.
  # Filter (QueryTags): view only. Hidden tags outlive the page; a toggle
  # re-reads the delivered events from the Store and resets the stream.
  # Transactions sub-tab (ADR 20, EctoTransactions): read from Report only while
  # it is shown, at most every @txn_refresh_ms; its view is bounded
  # (EctoTimeline). Query rows are tagged as they arrive (EctoTags). Other pages
  # are read on demand, in start_async, one read at a time.

  use PhoenixDevToolbar.Panel

  import PhoenixDevToolbar.Components

  alias PhoenixDevToolbar.EctoExport
  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.Explain
  alias PhoenixDevToolbar.Notify
  alias PhoenixDevToolbar.NPlusOne
  alias PhoenixDevToolbar.PageData
  alias PhoenixDevToolbar.Panel
  alias PhoenixDevToolbar.Panels
  alias PhoenixDevToolbar.Panels.EctoTags
  alias PhoenixDevToolbar.Panels.EctoTimeline
  alias PhoenixDevToolbar.Panels.EctoTransactions
  alias PhoenixDevToolbar.Plugins
  alias PhoenixDevToolbar.QueryTags
  alias PhoenixDevToolbar.Report
  alias PhoenixDevToolbar.Store
  alias PhoenixDevToolbar.Transactions
  alias PhoenixDevToolbar.Truncate

  # Rows kept in the DOM; the Store keeps 500 events per plugin and session.
  @dom_limit 500
  # Expanded rows and EXPLAIN plans kept beside the stream (rows render their
  # details only when open, ADR 04): the newest seqs win.
  @side_limit 50
  # Source chips in the filter row; the others stay shown.
  @chip_limit 50
  # The Transactions view is read at most this often (app env for the tests).
  @txn_refresh_ms 500
  @findings 20
  @sub_tabs ~w(queries transactions)
  @sorts %{"newest" => :newest, "longest" => :longest, "idle" => :idle}

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     socket
     |> stream_configure(:queries, dom_id: &"pdt-query-#{&1.seq}")
     |> assign(
       n_plus_one: nil,
       groups: [],
       detected: 0,
       flagged: MapSet.new(),
       shown: :queue.new(),
       open: MapSet.new(),
       plans: %{},
       explaining: nil,
       exporting: nil,
       queries?: false,
       export_choice: %{format: "short", explain?: false},
       hidden: MapSet.new(),
       tag_counts: %{},
       total: 0,
       visible: 0,
       upto: 0,
       ecto_tab: "queries",
       tagged: EctoTags.new(),
       tags: %{},
       txn_timer: nil
     )
     |> reset_transactions()}
  end

  @impl PhoenixDevToolbar.Panel
  def handle_reset(events, socket) do
    # A new page: an EXPLAIN still running is stopped, so it never holds a
    # pool connection past its page (the task's exit rolls it back).
    socket =
      socket
      |> cancel_explain()
      |> cancel_export()
      |> cancel_conflicts()
      |> reset_transactions()
      |> assign(
        open: MapSet.new(),
        plans: %{},
        explaining: nil,
        exporting: nil
      )

    socket |> restream(events) |> read_on_reset(events)
  end

  # Folds `events` from scratch and replaces the rows with the visible ones.
  # Plans and open details are kept: the rows that come back keep them.
  defp restream(socket, events) do
    threshold = Plugins.Ecto.n_plus_one(socket.assigns[:config])

    socket =
      assign(socket,
        n_plus_one: NPlusOne.new(threshold),
        groups: [],
        detected: 0,
        flagged: MapSet.new(),
        shown: :queue.new(),
        queries?: false,
        tag_counts: %{},
        total: 0,
        visible: 0,
        upto: 0,
        tagged: EctoTags.new(),
        tags: %{}
      )

    {queries, socket} = detect(events, socket)
    # The whole page at once: exact also where a `begin` was trimmed.
    socket = assign(socket, :tags, page_tags(events, queries))

    stream(socket, :queries, Enum.map(queries, &with_side(socket, &1)),
      reset: true,
      limit: -@dom_limit
    )
  end

  @impl PhoenixDevToolbar.Panel
  def handle_events(events, socket) do
    {queries, socket} = detect(events, socket)
    socket = Enum.reduce(queries, socket, &stream_insert(&2, :queries, &1, limit: -@dom_limit))
    maybe_refresh(socket, events)
  end

  @impl PhoenixDevToolbar.Panel
  def handle_info(:txn_refresh, socket),
    do: socket |> assign(:txn_timer, nil) |> refresh_if_shown()

  def handle_info(_message, socket), do: socket

  # Folds the queries into the detector; a query at or past its group's
  # threshold is marked for its row. The detector itself changes on every
  # query: only its groups are rendered, assigned apart so the list re-renders
  # when they change.
  defp detect(events, socket) do
    # Every event goes through the detector (a Clear marker resets it); only
    # queries become rows.
    {marked, n_plus_one} =
      Enum.map_reduce(events, socket.assigns.n_plus_one, fn event, state ->
        {state, result} = NPlusOne.add(state, event)
        {mark(event, result), state}
      end)

    {queries, tagged} =
      marked
      |> Enum.filter(&(&1.kind == :query))
      |> Enum.map_reduce(socket.assigns.tagged, &tag/2)

    hidden = socket.assigns.hidden
    visible = Enum.filter(queries, &QueryTags.visible?(&1.data, hidden))

    socket =
      socket
      |> assign(:n_plus_one, n_plus_one)
      |> assign(:tagged, tagged)
      |> update(:tags, &keep_tags(&1, queries))
      |> assign(:groups, NPlusOne.groups(n_plus_one))
      |> assign(:detected, NPlusOne.detected(n_plus_one))
      |> update(:flagged, &flag(&1, queries))
      |> update(:shown, &show(&1, visible))
      |> update(:queries?, &(&1 or queries != []))
      |> update(
        :tag_counts,
        &Enum.reduce(queries, &1, fn q, acc -> QueryTags.count(acc, q.data) end)
      )
      |> update(:total, &(&1 + length(queries)))
      |> update(:visible, &(&1 + length(visible)))
      |> update(:upto, &Enum.reduce(events, &1, fn event, upto -> max(event.seq || 0, upto) end))

    {visible, socket}
  end

  defp page_tags(events, queries) do
    index = Transactions.index(events)

    for %{seq: seq} = event <- queries, entry = index[seq], into: %{} do
      {seq, %{txn: entry.txn, lock: lock_tag(entry.lock, event)}}
    end
  end

  # The row carries its tag, so a row never re-reads its page.
  defp tag(event, tagged) do
    {tagged, tag} = EctoTags.add(tagged, event)
    {put_tag(event, tag), tagged}
  end

  defp put_tag(event, nil), do: %{event | data: Map.drop(event.data, [:txn, :lock])}

  defp put_tag(event, %{txn: txn, lock: lock}),
    do: %{event | data: Map.merge(event.data, %{txn: txn, lock: lock_tag(lock, event)})}

  defp lock_tag(nil, _event), do: nil

  defp lock_tag(%{spec: spec}, %{data: data}) do
    mode = EctoTimeline.mode_text(%{scope: spec.scope, mode: spec.mode, sql: data[:sql]})
    %{mode: spec.mode, text: tag_text(mode, String.contains?(mode, "lock"))}
  end

  defp tag_text(mode, true), do: mode
  defp tag_text(mode, false), do: "lock: " <> mode

  # Kept for rows rendered again (details, EXPLAIN), like the rows themselves
  # bounded: the newest @dom_limit.
  defp keep_tags(tags, queries) do
    tags =
      for %{seq: seq, data: %{txn: txn} = data} <- queries, reduce: tags do
        acc -> Map.put(acc, seq, %{txn: txn, lock: data[:lock] && data.lock})
      end

    case map_size(tags) > @dom_limit do
      true -> Map.take(tags, tags |> Map.keys() |> Enum.sort() |> Enum.take(-@dom_limit))
      false -> tags
    end
  end

  defp mark(event, :ok), do: event
  defp mark(event, _detected), do: %{event | data: Map.put(event.data, :n_plus_one?, true)}

  # The seqs of tagged rows, so a row re-rendered with its plan keeps its tag.
  # Bounded like the DOM: the oldest past @dom_limit are dropped.
  defp flag(flagged, queries) do
    flagged =
      for %{seq: seq, data: %{n_plus_one?: true}} <- queries, reduce: flagged do
        acc -> MapSet.put(acc, seq)
      end

    case MapSet.size(flagged) > @dom_limit do
      true -> flagged |> Enum.sort() |> Enum.take(-@dom_limit) |> MapSet.new()
      false -> flagged
    end
  end

  # The seqs of the rows in the DOM, oldest first, like the stream's limit: a
  # late EXPLAIN result for a row that left never brings it back.
  defp show(shown, queries) do
    shown = Enum.reduce(queries, shown, &:queue.in(&1.seq, &2))

    case :queue.len(shown) - @dom_limit do
      over when over > 0 -> elem(:queue.split(over, shown), 1)
      _within -> shown
    end
  end

  defp shown?(socket, seq), do: :queue.member(seq, socket.assigns.shown)

  @impl Phoenix.LiveComponent
  def handle_event("explain", %{"seq" => seq}, socket) do
    with nil <- socket.assigns.explaining,
         nil <- socket.assigns.exporting,
         true <- is_binary(seq),
         {seq, ""} <- Integer.parse(seq),
         %{} = event <- find(socket, seq) do
      repos = Map.get(socket.assigns.config || %{}, :repos, [])

      {:noreply,
       socket
       |> assign(:explaining, seq)
       |> show_plan(event, :running)
       |> start_async(:explain, fn -> {seq, Explain.run(event, repos)} end)}
    else
      _busy_or_unknown -> {:noreply, socket}
    end
  end

  def handle_event("explain", _params, socket), do: {:noreply, socket}

  # The form's choices, kept so a re-render (an export, a new query) shows
  # them instead of the defaults. Kept across pages.
  def handle_event("export_form", params, socket) do
    case export_format(params["format"]) do
      {:ok, format} ->
        choice = %{format: Atom.to_string(format), explain?: params["explain"] == "true"}
        {:noreply, assign(socket, :export_choice, choice)}

      :error ->
        {:noreply, socket}
    end
  end

  # Fixed strings only: never an atom from the client. A Copy refused while
  # busy (Copy is disabled then, but a click can race the render) still
  # answers the hook, which started a clipboard write in the click.
  def handle_event("export", params, socket) do
    with {:ok, format} <- export_format(params["format"]),
         "copy" <- params["action"] do
      export(socket, format, params["explain"] == "true")
    else
      _invalid -> {:noreply, socket}
    end
  end

  def handle_event("hide_plan", %{"seq" => seq}, socket) when is_binary(seq) do
    with {seq, ""} <- Integer.parse(seq),
         true <- seq != socket.assigns.explaining and shown?(socket, seq),
         %{} = event <- find(socket, seq) do
      {:noreply, show_plan(socket, event, nil)}
    else
      _unknown -> {:noreply, socket}
    end
  end

  def handle_event("toggle_details", %{"seq" => seq}, socket) when is_binary(seq) do
    with {seq, ""} <- Integer.parse(seq),
         true <- shown?(socket, seq),
         %{} = event <- find(socket, seq) do
      open = socket.assigns.open

      open =
        case MapSet.member?(open, seq) do
          true -> MapSet.delete(open, seq)
          false -> open |> MapSet.put(seq) |> newest(@side_limit)
        end

      {:noreply, socket |> assign(:open, open) |> insert_row(event)}
    else
      _unknown -> {:noreply, socket}
    end
  end

  def handle_event("toggle_details", _params, socket), do: {:noreply, socket}

  # Only tags of this page's queries: the client never grows `hidden`.
  def handle_event("filter", %{"tag" => tag}, socket) when is_binary(tag) do
    case Map.has_key?(socket.assigns.tag_counts, tag) do
      true -> {:noreply, socket |> update(:hidden, &QueryTags.toggle(&1, tag)) |> refilter()}
      false -> {:noreply, socket}
    end
  end

  def handle_event("filter", _params, socket), do: {:noreply, socket}

  def handle_event("filter_all", _params, socket),
    do: {:noreply, socket |> assign(:hidden, MapSet.new()) |> refilter()}

  def handle_event("filter_none", _params, socket) do
    tags = Map.keys(socket.assigns.tag_counts)
    {:noreply, socket |> update(:hidden, &QueryTags.hide(&1, tags)) |> refilter()}
  end

  def handle_event("hide_plan", _params, socket), do: {:noreply, socket}

  def handle_event("ecto_tab", %{"tab" => tab}, socket) when tab in @sub_tabs,
    do: {:noreply, show_tab(socket, tab)}

  def handle_event("txn_sort", %{"sort" => sort}, socket) when is_map_key(@sorts, sort),
    do: {:noreply, socket |> assign(:txn_sort, Map.fetch!(@sorts, sort)) |> refresh()}

  def handle_event("txn_locks_only", _params, %{assigns: %{txn_view: %{} = view}} = socket),
    do: {:noreply, socket |> assign(:txn_locks_only, not view.locks_only?) |> refresh()}

  def handle_event("txn_lanes", %{"seq" => seq}, socket) when is_binary(seq) do
    with {seq, ""} <- Integer.parse(seq),
         true <- card?(socket, seq) do
      open = socket.assigns.txn_open

      open =
        case MapSet.member?(open, seq) do
          true -> MapSet.delete(open, seq)
          false -> open |> MapSet.put(seq) |> newest(@side_limit)
        end

      {:noreply, socket |> assign(:txn_open, open) |> refresh()}
    else
      _unknown -> {:noreply, socket}
    end
  end

  # Only a figure of the view: the set holds no more than the findings shown.
  def handle_event("txn_figure", %{"key" => key}, %{assigns: %{txn_view: %{} = view}} = socket) do
    case Enum.any?(view.findings, &match?(%{figure_toggle: %{key: ^key}}, &1)) do
      true ->
        toggled = socket.assigns.txn_figures
        toggled = toggle(toggled, key, MapSet.member?(toggled, key))
        {:noreply, socket |> assign(:txn_figures, toggled) |> refresh()}

      false ->
        {:noreply, socket}
    end
  end

  def handle_event("goto_txn", %{"seq" => seq}, socket) when is_binary(seq) do
    case Integer.parse(seq) do
      {seq, ""} -> {:noreply, goto_txn(socket, seq)}
      _invalid -> {:noreply, socket}
    end
  end

  def handle_event("goto_query", %{"seq" => seq}, socket) when is_binary(seq) do
    case Integer.parse(seq) do
      {seq, ""} -> {:noreply, goto_query(socket, seq)}
      _invalid -> {:noreply, socket}
    end
  end

  # The filter hid the row a link asked for: show everything, then go there.
  def handle_event("show_hidden", _params, %{assigns: %{notice: {:filtered, seq}}} = socket),
    do: {:noreply, socket |> assign(:hidden, MapSet.new()) |> refilter() |> goto_query(seq)}

  def handle_event("check_pages", _params, %{assigns: %{conflicts: :reading}} = socket),
    do: {:noreply, socket}

  def handle_event("check_pages", _params, socket) do
    sids = socket.assigns.page.sids
    # The app env is the tests' seam, to hold a read open.
    read =
      Application.get_env(:phoenix_dev_toolbar, :lock_conflicts_reader, &Report.lock_conflicts/1)

    {:noreply,
     socket
     |> assign(:conflicts, :reading)
     |> start_async(:conflicts, fn -> read_conflicts(read, sids) end)}
  end

  # Stale or malformed: a button of a view that is gone.
  def handle_event(event, _params, socket)
      when event in ~w(ecto_tab txn_sort txn_locks_only txn_lanes txn_figure goto_txn goto_query
                        show_hidden),
      do: {:noreply, socket}

  # Clear is an event in the Store (ADR 08): the Ecto summary (the badge) and
  # this tab fold it like any other, and a page re-read keeps it.
  def handle_event("clear_n_plus_one", _params, socket) do
    case List.last(socket.assigns.page.sids) do
      nil ->
        {:noreply, socket}

      sid ->
        _ = Store.insert(sid, Event.new(:ecto, :n_plus_one_cleared, %{}))
        Notify.event(sid)
        {:noreply, socket}
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(:conflicts, {:ok, conflicts}, socket),
    do: {:noreply, assign(socket, :conflicts, conflicts)}

  # A page change cancels the read.
  def handle_async(:conflicts, {:exit, {:shutdown, :cancel}}, socket), do: {:noreply, socket}

  def handle_async(:conflicts, {:exit, reason}, socket),
    do: {:noreply, assign(socket, :conflicts, {:error, Truncate.inspect_value(reason)})}

  def handle_async(:explain, {:ok, {seq, result}}, socket) do
    socket = assign(socket, :explaining, nil)

    case shown?(socket, seq) && find(socket, seq) do
      %{} = event -> {:noreply, show_plan(socket, event, result)}
      _gone -> {:noreply, socket}
    end
  end

  def handle_async(:explain, {:exit, reason}, socket) do
    seq = socket.assigns.explaining
    socket = assign(socket, :explaining, nil)

    case seq && shown?(socket, seq) && find(socket, seq) do
      %{} = event ->
        {:noreply, show_plan(socket, event, {:error, Truncate.inspect_value(reason)})}

      _gone ->
        {:noreply, socket}
    end
  end

  # `page` is the page the export was built from: the hook drops an export
  # whose page is no longer the form's (the LiveView joined meanwhile).
  def handle_async(:export, {:ok, {page, payload}}, socket) do
    {:noreply,
     socket
     |> assign(:exporting, nil)
     |> push_event("pdt:export", %{payload: payload, page: page})}
  end

  # A page change cancels the export: the hook already dropped its copy.
  def handle_async(:export, {:exit, {:shutdown, :cancel}}, socket),
    do: {:noreply, assign(socket, :exporting, nil)}

  def handle_async(:export, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:exporting, nil)
     |> export_failed("the export crashed: " <> Truncate.inspect_value(reason))}
  end

  # The events delivered so far only (seq up to `upto`): newer ones are still
  # on their way to handle_events, reading them here would count them twice.
  defp refilter(socket) do
    upto = socket.assigns.upto

    events =
      for %{plugin: :ecto, seq: seq} = event <- PageData.read_all(socket.assigns.page.sids),
          seq <= upto,
          do: event

    restream(socket, events)
  end

  ## Transactions

  defp reset_transactions(socket),
    do:
      assign(socket,
        txn_view: nil,
        txn_sort: :newest,
        txn_locks_only: nil,
        txn_open: MapSet.new(),
        txn_figures: MapSet.new(),
        txn_warn?: false,
        txn_pinned: nil,
        txn_read_at: nil,
        conflicts: nil,
        target: nil,
        notice: nil
      )

  # A page shown in this tab is read once, for the sub-tab's warn mark.
  defp read_on_reset(socket, []), do: socket
  defp read_on_reset(socket, _events), do: socket |> refresh() |> drop_hidden_view()

  defp show_tab(socket, "transactions"),
    do: socket |> assign(ecto_tab: "transactions", notice: nil) |> refresh()

  defp show_tab(socket, tab), do: socket |> assign(:ecto_tab, tab) |> drop_hidden_view()

  # A view not shown is not kept: only its warn mark.
  defp drop_hidden_view(%{assigns: %{ecto_tab: "transactions"}} = socket), do: socket
  defp drop_hidden_view(socket), do: assign(socket, :txn_view, nil)

  # New queries re-read a shown view, at most every @txn_refresh_ms; a
  # throttled read is scheduled, so the last query is never missed.
  defp maybe_refresh(%{assigns: %{ecto_tab: "transactions"}} = socket, [_ | _]),
    do: throttled_refresh(socket, wait_ms(socket.assigns.txn_read_at))

  defp maybe_refresh(socket, _events), do: socket

  defp wait_ms(nil), do: 0

  defp wait_ms(at) do
    interval = Application.get_env(:phoenix_dev_toolbar, :txn_refresh_ms, @txn_refresh_ms)
    max(at + interval - System.monotonic_time(:millisecond), 0)
  end

  defp throttled_refresh(socket, 0), do: refresh(socket)

  defp throttled_refresh(%{assigns: %{txn_timer: ref}} = socket, _wait) when ref != nil,
    do: socket

  defp throttled_refresh(socket, wait) do
    ref = Panel.send_after(Panels.Ecto, socket.assigns.id, :txn_refresh, wait)
    assign(socket, :txn_timer, ref)
  end

  defp refresh_if_shown(%{assigns: %{ecto_tab: "transactions", shown?: true}} = socket),
    do: refresh(socket)

  defp refresh_if_shown(socket), do: socket

  defp refresh(socket) do
    sids = socket.assigns.page.sids

    {transactions, findings} =
      PageData.safe(
        fn ->
          {Report.transactions(sids, children: false, verbose: true),
           Report.lock_findings(sids, children: false, limit: @findings)}
        end,
        {[], []}
      )

    view =
      EctoTimeline.build(transactions, findings,
        sort: socket.assigns.txn_sort,
        locks_only: socket.assigns.txn_locks_only,
        open: socket.assigns.txn_open,
        figures: socket.assigns.txn_figures,
        pinned: socket.assigns.txn_pinned,
        loose: &loose(socket, &1)
      )

    assign(socket,
      txn_view: view,
      txn_warn?: view.findings != [],
      txn_read_at: System.monotonic_time(:millisecond)
    )
  end

  # A statement outside any transaction, drawn as the other side of a wait: its
  # lock ends with it.
  defp loose(socket, seq) do
    with %{} = event <- find(socket, seq),
         %{lock: %{spec: spec} = lock} <- Transactions.index([event])[seq] do
      # Waiting for a pool connection is not waiting for the lock.
      duration = max((event.duration || 0) - queue_time(event.data), 0)

      %{
        seq: seq,
        loose?: true,
        at: DateTime.from_unix!(event.at - duration, :microsecond),
        outcome: :none,
        partial: false,
        held_us: duration,
        origin: List.first(List.wrap(event.data[:stacktrace])),
        statements: [%{seq: seq}],
        findings: [],
        locks: [
          %{
            order: 1,
            seq: seq,
            mode: spec.mode,
            explicit: spec.explicit,
            scope: spec.scope,
            tables: spec.tables,
            rows: lock.rows,
            row: lock[:row],
            option: spec.option,
            requested_us: 0,
            duration_us: duration,
            held_us: 0,
            result: lock.result,
            sql: lock.sql
          }
        ]
      }
    else
      _none -> nil
    end
  end

  defp queue_time(%{times: %{queue_time: queue}}) when is_integer(queue), do: queue
  defp queue_time(_data), do: 0

  defp card?(%{assigns: %{txn_view: %{cards: cards}}}, seq),
    do: Enum.any?(cards, &(&1.seq == seq))

  defp card?(_socket, _seq), do: false

  defp goto_txn(socket, seq) do
    socket =
      socket
      |> assign(ecto_tab: "transactions", txn_pinned: seq, notice: nil)
      |> refresh()

    case card?(socket, seq) do
      true -> push_event(socket, "pdt:reveal", %{id: "pdt-txn-#{seq}"})
      false -> assign(socket, :notice, {:no_txn, seq})
    end
  end

  defp goto_query(socket, seq) do
    socket = socket |> assign(ecto_tab: "queries", notice: nil) |> drop_hidden_view()

    case {shown?(socket, seq), find(socket, seq)} do
      {true, %{} = event} -> socket |> target(event) |> reveal_query(seq)
      {false, %{} = event} -> assign(socket, :notice, missing_row(socket, event))
      {_shown, nil} -> assign(socket, :notice, {:gone, seq})
    end
  end

  defp missing_row(socket, %{seq: seq, data: data}) do
    case QueryTags.visible?(data, socket.assigns.hidden) do
      true -> {:older, seq}
      false -> {:filtered, seq}
    end
  end

  # Marks the row, and unmarks the one marked before.
  defp target(socket, event) do
    before = socket.assigns.target
    socket = assign(socket, :target, event.seq)

    case before && before != event.seq && shown?(socket, before) && find(socket, before) do
      %{} = previous -> socket |> insert_row(previous) |> insert_row(event)
      _none -> insert_row(socket, event)
    end
  end

  defp reveal_query(socket, seq), do: push_event(socket, "pdt:reveal", %{id: "pdt-query-#{seq}"})

  # Runs in the task: only the bounded result reaches the panel.
  defp read_conflicts(read, sids) do
    all = read.(limit: nil)
    # What only this page has is already listed above.
    found = Enum.filter(all, fn conflict -> Enum.any?(conflict.sides, &(&1.sid not in sids)) end)
    mine? = fn conflict -> Enum.any?(conflict.sides, &(&1.sid in sids)) end
    {mine, others} = Enum.split_with(found, mine?)
    {_date, {hour, minute, second}} = :calendar.local_time()

    items =
      (mine ++ others)
      |> Enum.take(@findings)
      |> Enum.map(&conflict_item(&1, mine?.(&1), sids))

    %{
      read_at: Enum.map_join([hour, minute, second], ":", &pad/1),
      found: length(all),
      total: length(found),
      items: items
    }
  end

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")

  defp conflict_item(conflict, mine?, sids) do
    %{
      kind: conflict.kind,
      severity: severity(conflict.kind),
      certain?: conflict.certain,
      text: conflict.text,
      mine?: mine?,
      sides:
        for side <- Enum.take(conflict.sides, 4) do
          %{
            txn: side.txn,
            seq: side.seq,
            path: side.path && Truncate.prefix(side.path, 80),
            page_sid: side.page_sid,
            here?: side.sid in sids,
            place: EctoTimeline.place(side)
          }
        end
    }
  end

  defp severity(kind) when kind in [:deadlock, :lock_timeout, :serialization], do: :error
  defp severity(_kind), do: :warn

  defp cancel_conflicts(%{assigns: %{conflicts: :reading}} = socket),
    do: cancel_async(socket, :conflicts)

  defp cancel_conflicts(socket), do: socket

  defp export(%{assigns: %{explaining: nil, exporting: nil}} = socket, format, explain?) do
    page = Map.take(socket.assigns.page, [:root, :sids, :path])
    config = socket.assigns.config

    {:noreply,
     socket
     |> assign(:exporting, format)
     |> start_async(:export, fn ->
       {page_key(page), EctoExport.page(page, format, explain?, config)}
     end)}
  end

  defp export(socket, _format, _explain?),
    do: {:noreply, export_failed(socket, "the tab is busy, try again in a moment")}

  defp export_failed(socket, reason),
    do: push_event(socket, "pdt:export", %{error: reason, page: page_key(socket.assigns.page)})

  defp cancel_explain(%{assigns: %{explaining: nil}} = socket), do: socket
  defp cancel_explain(socket), do: cancel_async(socket, :explain)

  defp cancel_export(%{assigns: %{exporting: nil}} = socket), do: socket
  defp cancel_export(socket), do: cancel_async(socket, :export)

  defp export_format("short"), do: {:ok, :short}
  defp export_format("full"), do: {:ok, :full}
  defp export_format(_other), do: :error

  # The page an export is built from, as the hook compares it.
  defp page_key(page), do: Enum.join(page.sids, ",")

  # Relative to the panel's URL (<path>/panel): <path>/export/ecto.json.
  defp download_href(page, %{format: format, explain?: explain?}) do
    "export/ecto.json?" <>
      URI.encode_query(%{
        "format" => format,
        "explain" => to_string(explain? and format == "full"),
        "root" => page.root,
        "sids" => Enum.join(page.sids, ",")
      })
  end

  # Only this page's sids: a seq from another page is not found.
  defp find(socket, seq) do
    Enum.find_value(socket.assigns.page.sids, fn sid ->
      case Store.event(sid, seq) do
        %{plugin: :ecto, kind: :query} = event -> event
        _other -> nil
      end
    end)
  end

  defp show_plan(socket, event, plan) do
    plans =
      case plan do
        nil -> Map.delete(socket.assigns.plans, event.seq)
        plan -> socket.assigns.plans |> Map.put(event.seq, plan) |> newest_plans()
      end

    socket |> assign(:plans, plans) |> insert_row(event)
  end

  # Re-renders a row from the Store's event plus what the component keeps for
  # it: its plan, its N+1 tag and whether its details are open.
  defp insert_row(socket, event),
    do: stream_insert(socket, :queries, with_side(socket, event), limit: -@dom_limit)

  defp with_side(socket, event) do
    %{plans: plans, flagged: flagged, open: open} = socket.assigns

    data =
      event.data
      |> Map.put(:n_plus_one?, MapSet.member?(flagged, event.seq))
      |> Map.put(:open?, MapSet.member?(open, event.seq))
      |> Map.put(:target?, socket.assigns.target == event.seq)
      |> Map.merge(Map.get(socket.assigns.tags, event.seq, %{}))
      |> put_plan(Map.get(plans, event.seq))

    %{event | data: data}
  end

  defp put_plan(data, nil), do: Map.delete(data, :plan)
  defp put_plan(data, plan), do: Map.put(data, :plan, plan)

  defp toggle(set, key, true), do: MapSet.delete(set, key)
  # Keys of findings long gone are dropped.
  defp toggle(set, key, false) when is_binary(key) do
    case MapSet.size(set) >= @side_limit do
      true -> MapSet.new([key])
      false -> MapSet.put(set, key)
    end
  end

  defp newest(set, limit) do
    case MapSet.size(set) > limit do
      true -> set |> Enum.sort() |> Enum.take(-limit) |> MapSet.new()
      false -> set
    end
  end

  defp newest_plans(plans) do
    case map_size(plans) > @side_limit do
      true -> plans |> Map.take(plans |> Map.keys() |> Enum.sort() |> Enum.take(-@side_limit))
      false -> plans
    end
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id="pdt-ecto">
      <.sub_tabs
        tab={@ecto_tab}
        count={txn_count(@ecto_tab, @txn_view, @tagged)}
        warn?={@txn_warn? or @tagged.alert?}
        target={@myself}
      />
      <.notice :if={@notice} notice={@notice} target={@myself} />
      <div
        id="pdt-ecto-queries"
        role="tabpanel"
        aria-labelledby="pdt-ecto-tab-queries"
        hidden={@ecto_tab != "queries"}
      >
        <.n_plus_one_list
          :if={@detected > 0}
          groups={@groups}
          detected={@detected}
          root={@page.root}
          target={@myself}
        />
        <.export_form
          :if={@queries?}
          exporting={@exporting != nil}
          busy={@exporting != nil or @explaining != nil}
          choice={@export_choice}
          href={download_href(@page, @export_choice)}
          page={page_key(@page)}
          target={@myself}
        />
        <.filter_row
          :if={@queries?}
          counts={@tag_counts}
          hidden={@hidden}
          total={@total}
          visible={@visible}
          target={@myself}
        />
        <ul id="pdt-queries" class="pdt-list" phx-update="stream">
          <li id="pdt-queries-empty" class="pdt-list__empty">No queries yet.</li>
          <.query_row
            :for={{id, event} <- @streams.queries}
            id={id}
            event={event}
            root={@page.root}
            target={@myself}
          />
        </ul>
      </div>
      <div
        id="pdt-ecto-transactions"
        role="tabpanel"
        aria-labelledby="pdt-ecto-tab-transactions"
        hidden={@ecto_tab != "transactions"}
      >
        <EctoTransactions.transactions
          :if={@ecto_tab == "transactions"}
          view={@txn_view}
          sort={@txn_sort}
          pinned={@txn_pinned}
          conflicts={@conflicts}
          sids={@page.sids}
          target={@myself}
        />
      </div>
    </div>
    """
  end

  defp txn_count("transactions", %{total: total}, _tagged), do: total
  defp txn_count(_tab, _view, %{count: count}), do: count

  attr :tab, :string, required: true
  attr :count, :integer, required: true
  attr :warn?, :boolean, required: true
  attr :target, :any, required: true

  defp sub_tabs(assigns) do
    ~H"""
    <nav class="pdt-subtabs" role="tablist" aria-label="Ecto">
      <button
        :for={{tab, label} <- [{"queries", "Queries"}, {"transactions", "Transactions"}]}
        id={"pdt-ecto-tab-" <> tab}
        type="button"
        role="tab"
        aria-selected={to_string(@tab == tab)}
        aria-controls={"pdt-ecto-" <> tab}
        tabindex={if(@tab == tab, do: "0", else: "-1")}
        class={["pdt-subtab", @tab == tab && "pdt-subtab--active"]}
        phx-click="ecto_tab"
        phx-value-tab={tab}
        phx-target={@target}
      >
        {label}
        <span :if={tab == "transactions"} id="pdt-txn-tab-count" class="pdt-filter__count">
          {@count}
        </span>
        <span
          :if={tab == "transactions" and @warn?}
          id="pdt-txn-tab-warn"
          class="pdt-subtab__warn"
          title="Lock findings on this page"
        >
          <span aria-hidden="true">!</span><span class="pdt-sr-only">, has lock findings</span>
        </span>
      </button>
    </nav>
    """
  end

  attr :notice, :any, required: true
  attr :target, :any, required: true

  # A link whose destination is not on screen says so.
  defp notice(assigns) do
    ~H"""
    <p id="pdt-ecto-notice" class="pdt-txn__note" role="status">
      <%= case @notice do %>
        <% {:filtered, seq} -> %>
          Query #{seq} is hidden by the filter.
          <button
            id="pdt-show-hidden"
            type="button"
            class="pdt-button pdt-button--small"
            phx-click="show_hidden"
            phx-target={@target}
          >
            Show all and go to it
          </button>
        <% {:older, seq} -> %>
          Query #{seq} is older than the rows kept in the Queries list.
        <% {:gone, seq} -> %>
          Query #{seq} is no longer stored.
        <% {:no_txn, seq} -> %>
          Transaction #{seq} is no longer stored.
      <% end %>
    </p>
    """
  end

  attr :counts, :map, required: true, doc: "tag => number of the page's queries"
  attr :hidden, :any, required: true, doc: "the MapSet of tags turned off"
  attr :total, :integer, required: true
  attr :visible, :integer, required: true
  attr :target, :any, required: true

  defp filter_row(assigns) do
    {chips, more} = QueryTags.ordered(assigns.counts, @chip_limit)
    assigns = assign(assigns, chips: chips, more: more)

    ~H"""
    <div
      id="pdt-ecto-filter"
      class="pdt-export pdt-filter"
      role="group"
      aria-label="Filter queries by tag"
    >
      <span class="pdt-export__label">Show</span>
      <button
        :for={{tag, label, n} <- @chips}
        id={"pdt-filter-" <> chip_id(tag)}
        type="button"
        class="pdt-filter__chip"
        phx-click="filter"
        phx-value-tag={tag}
        phx-target={@target}
        aria-pressed={to_string(not MapSet.member?(@hidden, tag))}
        data-pdt-keep-focus
      >
        {label} <span class="pdt-filter__count">{n}</span>
      </button>
      <span :if={@more > 0} class="pdt-hint">+{@more} more tables</span>
      <button
        id="pdt-filter-all"
        type="button"
        class="pdt-button pdt-button--small"
        phx-click="filter_all"
        phx-target={@target}
      >
        all
      </button>
      <button
        id="pdt-filter-none"
        type="button"
        class="pdt-button pdt-button--small"
        phx-click="filter_none"
        phx-target={@target}
      >
        none
      </button>
      <span id="pdt-ecto-filter-count" class="pdt-hint" aria-live="polite">
        {@visible} of {@total} shown
      </span>
    </div>
    """
  end

  # A DOM id from a tag: table names may hold any character.
  defp chip_id(tag), do: Base.url_encode64(tag, padding: false)

  attr :exporting, :boolean, required: true
  attr :busy, :boolean, required: true, doc: "an export or an EXPLAIN is running"
  attr :href, :string, required: true, doc: "the Download link, relative to the panel"
  attr :choice, :map, required: true, doc: "%{format: \"short\" | \"full\", explain?: boolean}"
  attr :page, :string, required: true, doc: "the page's sids, comma separated"
  attr :target, :any, required: true

  defp export_form(assigns) do
    ~H"""
    <form
      id="pdt-ecto-export"
      class="pdt-export"
      phx-change="export_form"
      phx-submit="export"
      phx-target={@target}
      phx-hook="PdtExport"
      data-pdt-page={@page}
      aria-label="Export queries as JSON"
    >
      <span class="pdt-export__label">Export JSON</span>
      <label>
        <input
          id="pdt-export-short"
          type="radio"
          name="format"
          value="short"
          checked={@choice.format == "short"}
        /> short
      </label>
      <label title="Every captured detail, N+1 tags and timings">
        <input
          id="pdt-export-full"
          type="radio"
          name="format"
          value="full"
          checked={@choice.format == "full"}
        /> full
      </label>
      <label title="Full export only: runs EXPLAIN for up to 50 SELECTs (15 s at most)">
        <input
          id="pdt-export-explain"
          type="checkbox"
          name="explain"
          value="true"
          checked={@choice.explain?}
        /> with EXPLAIN
      </label>
      <a id="pdt-export-download" href={@href} download class="pdt-button pdt-button--small">
        Download
      </a>
      <button
        id="pdt-export-copy"
        type="submit"
        name="action"
        value="copy"
        class="pdt-button pdt-button--small"
        disabled={@busy}
        aria-busy={to_string(@busy)}
      >
        Copy
      </button>
      <span id="pdt-export-status" class="pdt-hint" aria-live="polite">
        {if(@exporting, do: "exporting…", else: "")}
      </span>
      <span id="pdt-export-result" class="pdt-hint" phx-update="ignore" aria-live="polite"></span>
    </form>
    """
  end
end

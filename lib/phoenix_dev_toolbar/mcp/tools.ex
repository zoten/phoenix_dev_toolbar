defmodule PhoenixDevToolbar.Mcp.Tools do
  @moduledoc false
  # The MCP tools (ADR 15): read-only views over `PhoenixDevToolbar.Report`.
  # Pure: no conn. Every result goes through `Mcp.Json.safe/1`.

  alias PhoenixDevToolbar.AssignsShape
  alias PhoenixDevToolbar.Label
  alias PhoenixDevToolbar.Mcp.Cap
  alias PhoenixDevToolbar.Mcp.Json
  alias PhoenixDevToolbar.PageLookup
  alias PhoenixDevToolbar.Report
  alias PhoenixDevToolbar.Store
  alias PhoenixDevToolbar.Truncate

  @type definition :: %{String.t() => term()}
  @type opts :: [
          base_url: String.t(),
          assigns_timeout: pos_integer(),
          max_result_bytes: pos_integer() | :infinity
        ]

  @max_path 2048
  @default_max_bytes 60_000
  @group_by %{"caller" => :caller, "origin" => :origin, "callback" => :callback, "sql" => :sql}
  # What `Session.new_sid/0` makes (12 random bytes, URL-safe Base64).
  @captured_sid_shape ~r/\A[A-Za-z0-9_-]{16}\z/
  @transaction_sorts %{"time" => :time, "longest" => :longest, "idle" => :idle}
  # Locks listed per transaction, and per side of a lock conflict, in a compact
  # result: the ones a finding names are always kept.
  @transaction_locks 30
  @side_locks 10
  @page_findings 20
  # Carried by every locks answer, empty or not (ADR 20).
  @unseen "Not seen: locks of untracked processes (jobs, other nodes, psql), foreign key and unique index locks, triggers and functions, repos other than Postgres, a row named otherwise than by id or the same SQL, a search_path set outside the transaction. An empty answer does not mean no contention."

  @sid_prop %{
    "type" => "string",
    "description" =>
      "Page id (sid) from list_pages: pass the request sid, the page tools cover its LiveViews (a connected-mount sid reads as its page). Wins over path. Default: the newest page."
  }
  @path_prop %{
    "type" => "string",
    "description" => "Exact request path of the page, e.g. \"/posts\". Picks its newest capture."
  }
  @no_page_hint "Load the page first (a browser, or curl with Accept: text/html); captured data expires after 10 minutes."

  @doc "The tool definitions for `tools/list`."
  @spec list() :: [definition()]
  def list do
    [
      tool(
        "list_pages",
        "List captured pages",
        "Lists the pages the toolbar captured, newest first, each with a panel_url. A request row lists its connected LiveView sessions in live_views (sid, view, path, started_at, events; at most 10, live_views_more when cut). Rows carry label (the actor, set by the app's label: config or ?pdt_label=name on a request); filter with label or view (newest page for a path or view: limit: 1). Rows leave out the owner pid unless verbose: true. Pass the request sid to the page tools: they cover its LiveViews, and a connected-mount sid reads as its page. project_root is the directory of the checkout the server runs (null when unknown). When several dev servers run, compare project_root with your working directory before trusting a result.",
        %{
          "path" => @path_prop,
          "path_prefix" => %{
            "type" => "string",
            "description" => "Only pages whose path starts with this."
          },
          "since" => %{
            "type" => "string",
            "description" =>
              "Only pages that started after this: a sid from an earlier list_pages, or an ISO 8601 timestamp."
          },
          "label" => %{
            "type" => "string",
            "description" =>
              "Only pages of this actor label (exact match), such as a persona or user id."
          },
          "view" => %{
            "type" => "string",
            "description" =>
              "Only pages whose LiveView (or one of its live_views) is this module, exactly as inspect/1 prints it, such as DemoWeb.PageLive."
          },
          "verbose" => %{
            "type" => "boolean",
            "description" => "Keep the owner pid string on rows and live_views.",
            "default" => false
          },
          "limit" => int_prop("Maximum pages to return.", 1, 50, 10),
          "offset" =>
            nonneg_prop(
              "Pages to skip, after filters (default 0). Repeat while truncated is true (use next_offset); " <>
                "more pages may remain when as many rows came back as `limit`."
            )
        }
      ),
      tool(
        "page_summary",
        "Summarize a page",
        "A compact page at a glance: request, query count and time, N+1 findings, slowest queries and callbacks, errors. Query counts leave out framework noise (such as Phoenix.Ecto.CheckRepoStatus), counted in queries.noise. Transaction statements (begin, commit, rollback) are left out of counts too, counted in queries.transactions. Items carry no SQL, params or assigns: pass verbose: true, or use page_queries and page_callbacks, for detail. project_root is the directory of the checkout the server runs (null when unknown). When several dev servers run, compare project_root with your working directory before trusting a result.",
        %{
          "sid" => @sid_prop,
          "path" => @path_prop,
          "verbose" => %{
            "type" => "boolean",
            "description" =>
              "Full query, callback and error items instead of compact ones; also keeps session.owner.",
            "default" => false
          }
        }
      ),
      tool(
        "page_queries",
        "List a page's Ecto queries",
        "The Ecto queries run for a page, with SQL, timings, origin (the Repo call site), caller (the LiveView, controller or on_mount frame that led to it; needs the repo's stacktrace: true), and the callback and event they ran in (span is the callback's seq group, as in page_callbacks; callback is request for a query outside any LiveView callback). With the LiveView plugin's trace_messages: true (OTP 27+), a query run by a handle_info or handle_async has callback handle_info or handle_async and message, the message's tag (null otherwise). noise tags framework queries (check_repo_status: Phoenix.Ecto.CheckRepoStatus), which page_summary leaves out of its counts. transaction marks begin, commit and rollback statements: kept in rows, left out of page_summary's counts and of groups. txn is the seq of the transaction the query ran in (see page_transactions), lock the database lock it asked for (mode, tables; explicit false is the row lock of an UPDATE or DELETE; row the rows by id, such as id = 1, null when the statement does not surely name them). Rows are compact by default (no params, times, stacktrace or timestamp; sql cut to 160 bytes, sql_truncated says when): pass verbose: true for full rows. Filter with callback (e.g. handle_event, request), event, span, seq_from and seq_to (inclusive); total counts the filtered rows. group_by (caller, origin, callback or sql) returns groups instead of rows: each with key, count, total_us, n_plus_one and the first query's sql, most queries first (noise left out); limit applies to groups, total counts groups and queries_total the queries grouped. verbose does not apply to groups, and sort is checked then ignored. Use it to see where the queries of one click go: group_by caller with event, then read the rows of one group with verbose.",
        Map.merge(page_props(), %{
          "limit" => int_prop("Maximum queries to return.", 1, 200, 50),
          "offset" => offset_prop(),
          "sort" => sort_prop(),
          "callback" => %{
            "type" => "string",
            "description" => "Only queries run in this callback, e.g. handle_event or request."
          },
          "event" => %{
            "type" => "string",
            "description" => "Only queries run in this LiveView event, e.g. save."
          },
          "span" => nonneg_prop("Only queries of this callback span (seq group)."),
          "seq_from" => nonneg_prop("Only queries with seq >= this."),
          "seq_to" => nonneg_prop("Only queries with seq <= this."),
          "verbose" => %{
            "type" => "boolean",
            "description" =>
              "Full rows (full SQL, params, times, stacktrace) instead of compact ones.",
            "default" => false
          },
          "group_by" => %{
            "type" => "string",
            "enum" => Map.keys(@group_by),
            "description" =>
              "Group the queries by caller, origin, callback (with its event) or sql, instead of listing them."
          }
        })
      ),
      tool(
        "page_callbacks",
        "List a page's LiveView callbacks",
        "The LiveView and LiveComponent callbacks of a page (mount, handle_event, ...) with timings and assigns changes. Filter with callback (e.g. handle_event, handle_info) and event. With the LiveView plugin's trace_messages: true (OTP 27+), every traced handle_info and handle_async is an entry too: inferred false, its duration_us, its queries, message (the tag only: an atom, a tuple's first atom, a broadcast's event, or the handle_async key) and error crashed when it crashed. inferred: true entries stand for the queries neither a callback nor a traced message owns (without tracing, all handle_info and handle_async; with it, async tasks and messages not recorded): their duration_us is null, never 0, so sum with a default; sort: \"slowest\" puts them last.",
        Map.merge(page_props(), %{
          "limit" => int_prop("Maximum callbacks to return.", 1, 200, 50),
          "offset" => offset_prop(),
          "sort" => sort_prop(),
          "callback" => %{
            "type" => "string",
            "description" => "Only this callback, e.g. handle_event or mount."
          },
          "event" => %{"type" => "string", "description" => "Only this LiveView event."}
        })
      ),
      tool(
        "page_interaction",
        "Count the queries of one click",
        "Trigger the event once in a browser, keep the page open, wait a second, call this; when usable is false, do what reason says. Counts the queries one LiveView event caused, a number to pin as a test budget: the newest handle_event of the page, or the newest named event. total is split into buckets that do not overlap: callback (run by the event's callback; certain except for a detached process of an earlier event that had not queried yet), tasks (by the async tasks it started, certain; started says how many; with the LiveView plugin's trace_messages: true also in the handle_async of those tasks), follow_up (in other callbacks and renders of the window, likely), inferred (no callback owns them: handle_info, and handle_async without tracing; a guess, which may hold another tab's broadcast or a poll). Tracing (trace_messages: true, OTP 27+) also names the message of each group, and a message without a query keeps the window open. The window ends at the page's next event or after quiet_ms without activity; the event's own task queries always count. transactions and noise are counted apart. groups lists the queries by bucket, caller and SQL. An unusable result still has its numbers: do not pin them. A test's count can differ: seed data, caches, job settings such as Oban inline, the dead render, and async work the test does not wait for. What stays invisible even when usable: a detached Task.start or spawn that has not queried yet, a start_async replaced by the same key, a timer (Process.send_after) that has not fired, processes without $callers.",
        Map.merge(page_props(), %{
          "event" => %{
            "type" => "string",
            "description" => "The LiveView event's name, e.g. save. Default: the newest event."
          },
          "quiet_ms" =>
            int_prop(
              "Silence that ends the window, in milliseconds. Raise it when a task runs long without a query before its handle_async.",
              50,
              10_000,
              500
            )
        })
      ),
      tool(
        "page_transactions",
        "List a page's transactions and locks",
        "Use it for a deadlock, a lock timeout, a page that blocks others or waits, or a transaction open too long. The database transactions of a page, grouped from its queries: outcome (commit, rollback, open, lost), how long each held its connection, and locks, the database locks in the order they were taken (order). mode: for_update, for_no_key_update, for_share, for_key_share; write is the row lock an UPDATE, DELETE or upsert takes without saying so (explicit false); table lock modes; exclusive or shared advisory locks (scope advisory_xact ends with the transaction, advisory_session only with an unlock). Locks are read for Postgres repos only (locks_note says so otherwise). released_by says what ended a lock (transaction_end, error, rollback_to_savepoint, unlock), held_certain false that the end is not proven (an error that a savepoint may have caught, keeping the lock; a lost connection or session); result unknown that the row count cannot tell. open_for_us is how long an open transaction has been open now, while held_us of an open one ends at its last statement. tables is empty when unknown; row names the rows by id (id = 1) when the WHERE surely does, the same row across different statements (a Repo.update and a SELECT FOR UPDATE), else null; rows is the redacted params preview. held_us is the time from the end of begin to the last statement; on a lock, from the end of its query to the release. idle_us is the part of held_us with no SQL running (Elixir holding the locks), longest_gap the longest such silence and after which query. requested_us is when the lock was asked for, from the end of begin; duration_us of a lock includes any wait. null means unknown, never zero. findings says what is wrong, one sentence each, with certain: true for what the database said or the statements prove, false for an inference from timing or order (waited, opposite_order), which the text words as likely. waited is listed from 10 ms behind the holder. Findings come most severe first, then by time lost; findings_total counts them all. Findings about other pages come from lock_conflicts. Not seen: locks of processes the toolbar does not track (background jobs, other nodes, a psql session), foreign key and unique index locks, triggers and functions, so no finding does not mean no contention. Tables with one name picked by a search_path set outside the transaction read as one. Rows are compact (sql cut to 160 bytes, no statements): pass verbose: true for every statement.",
        Map.merge(page_props(), %{
          "limit" => int_prop("Maximum transactions to return.", 1, 100, 20),
          "offset" => offset_prop(),
          "sort" => %{
            "type" => "string",
            "enum" => Map.keys(@transaction_sorts),
            "default" => "time",
            "description" =>
              "time (oldest first), longest (held_us first) or idle (idle_us first)."
          },
          "locks_only" => %{
            "type" => "boolean",
            "description" => "Only transactions that took a lock or have a finding.",
            "default" => false
          },
          "verbose" => %{
            "type" => "boolean",
            "description" => "Add every statement, and full SQL and params on the locks.",
            "default" => false
          }
        })
      ),
      tool(
        "lock_conflicts",
        "Find lock conflicts across pages",
        "Use it first for a deadlock, a lock timeout, a page blocking others or a transaction open too long: the other side is usually another tab or user, which no page tool shows. Lock findings across every captured page, most severe first: deadlock, lock_timeout and serialization (the database said so), waited (a lock query ended as the transaction holding the same row did, 10 ms or more of it behind that transaction; shorter is not listed), opposite_order (two processes take the same two locks the other way round: the usual cause of a deadlock), session_advisory, lock_outside_transaction (released at once) and held_idle (locks held with no SQL running). text is one sentence you can quote. certain: false is an inference from timing or order, never a fact. sides name each page (path, sid, panel_url), the query (seq) and its transaction (txn), the callback, event and origin, and its locks in order (row names the rows by id when known) with held_us (on a lock, from the end of its query to the release) and requested_us (from the end of begin). Not seen: locks of processes the toolbar does not track (background jobs, other nodes, a psql session), foreign key and unique index locks, triggers and functions, so an empty result does not mean no contention. Locks are read for Postgres repos only. note says what was read.",
        %{
          "since" => %{
            "type" => "string",
            "description" =>
              "Only queries after this: a sid from an earlier list_pages or page_summary (after that page started, never that page's own, to check a fix) or an ISO 8601 timestamp."
          },
          "limit" => int_prop("Maximum findings to return.", 1, 50, 20),
          "offset" => offset_prop(),
          "verbose" => %{
            "type" => "boolean",
            "description" => "Full SQL, params and every lock of each side.",
            "default" => false
          }
        }
      ),
      tool(
        "page_n_plus_one",
        "Find N+1 queries on a page",
        "Repeated queries (same SQL from the same origin) found on a page. ran_in names the callbacks and traced messages each repeated in (view, callback, event, message, seq, count); callers lists the distinct caller frames (the LiveView, controller or on_mount code above the Repo call) with counts, most frequent first.",
        page_props()
      ),
      tool(
        "page_telemetry",
        "List a page's telemetry events",
        "The :telemetry events and spans of a page recorded by the opt-in Telemetry plugin (ADR 18): the host's own spans, HTTP clients, mailers. Empty when the plugin is not configured. name is the dotted event name; kind is span (a :stop, with duration_us), exception (with error and stacktrace) or point (a plain event). metadata values are truncated, redacted strings. Only events fired in the page's processes or in tasks they started are recorded. Filter with name (a part of the dotted name) and kind.",
        Map.merge(page_props(), %{
          "limit" => int_prop("Maximum events to return.", 1, 200, 50),
          "offset" => offset_prop(),
          "sort" => sort_prop(),
          "name" => %{
            "type" => "string",
            "description" => "Only names containing this, e.g. checkout or my_app.payments."
          },
          "kind" => %{
            "type" => "string",
            "enum" => ["span", "exception", "point"],
            "description" => "Only this kind."
          }
        })
      ),
      tool(
        "page_errors",
        "List a page's errors",
        "Failures of a page: request exceptions, failed callbacks and renders, failed queries.",
        Map.merge(page_props(), %{
          "limit" => int_prop("Maximum errors to return.", 1, 100, 20),
          "offset" => offset_prop()
        })
      ),
      tool(
        "recent_errors",
        "List recent errors across pages",
        "The newest failures across every captured page, newest first, each with its page path, page_sid (a connected mount reads as its request) and panel_url. Catches crashes the page lookups miss: a handle_info crash, another browser tab. Check it after a change.",
        %{
          "since" => %{
            "type" => "string",
            "description" =>
              "Only errors after this: a sid from an earlier list_pages or page_summary (errors after that page started, never that page's own, so a fixed page shows none of its old crashes) or an ISO 8601 timestamp."
          },
          "limit" => int_prop("Maximum errors to return.", 1, 100, 20),
          "offset" => offset_prop()
        }
      ),
      tool(
        "compare_pages",
        "Compare two captures of a page",
        "Before and after a change: query, callback, render and unattributed count and time deltas, N+1 findings and errors fixed or new. Note a page's sid from page_summary, edit, reload the page, then call this with before: sid. The after page is the newest capture at that path started after before, unless after or path says otherwise.",
        %{
          "before" => %{
            "type" => "string",
            "description" =>
              "Sid of the earlier capture (from list_pages or page_summary), a string. To start from a path, call list_pages with path first."
          },
          "after" => %{
            "type" => "string",
            "description" =>
              "Sid of the later capture. Not with path. Default: see path. A connected mount sid reads as its page."
          },
          "path" => %{
            "type" => "string",
            "description" =>
              "Exact request path: compare with its newest capture started after before. Default: before's own path. A different path than before's gets a warning."
          }
        }
      ),
      tool(
        "page_report",
        "Report a page as Markdown",
        "The page summary as Markdown, ready to read or paste into a bug report: request line, totals, N+1 findings, slowest queries (with SQL) and callbacks, errors.",
        page_props()
      ),
      tool(
        "page_assigns_shape",
        "Weigh a LiveView's assigns",
        "The size of each assign of the page's LiveView, largest first, with no values: type, length, words (memory) and stream?. Look for big lists that should be streams. A stream's words are what the server holds; its items live in the client. Read live: the page must be open in a browser. live_view_sid and live_view_path name the LiveView read, which may be a later one than the page's path after live navigation. note says the newest capture had no live LiveView and an open tab of the same path was read instead; warning says the tab navigated away from the page's path.",
        Map.put(
          page_props(),
          "offset",
          nonneg_prop(
            "Assigns to skip (default 0). Repeat while truncated is true (use next_offset). " <>
              "Entries past the 100-entry cut (see omitted) are not reachable."
          )
        )
      )
    ]
  end

  defp page_props, do: %{"sid" => @sid_prop, "path" => @path_prop}

  defp offset_prop do
    nonneg_prop(
      "Rows to skip, after filters, sort and group_by and before limit (default 0). " <>
        "To read a long result in pieces, repeat the call while truncated is true (use " <>
        "next_offset). When limit ends the result (no truncated), rows remain while " <>
        "offset + returned < total, and there is no next_offset. total stays the full count."
    )
  end

  defp max_bytes_prop do
    nonneg_prop(
      "Cap on this result's size in bytes (its JSON text, or the Markdown of page_report), " <>
        "instead of the server's default of #{@default_max_bytes} bytes. 0 means no cap: the full result, " <>
        "which can be larger than your tool result limit. A cut result says truncated: true with a " <>
        "hint (and next_offset where offset applies)."
    )
  end

  defp sort_prop do
    %{
      "type" => "string",
      "enum" => ["order", "slowest"],
      "default" => "order",
      "description" => "\"order\" (oldest first) or \"slowest\" (longest duration first)."
    }
  end

  defp nonneg_prop(description),
    do: %{"type" => "integer", "minimum" => 0, "description" => description}

  defp int_prop(description, min, max, default) do
    %{
      "type" => "integer",
      "minimum" => min,
      "maximum" => max,
      "default" => default,
      "description" => description
    }
  end

  defp tool(name, title, description, properties) do
    %{
      "name" => name,
      "title" => title,
      "description" => description,
      "inputSchema" => %{
        "type" => "object",
        "properties" => Map.put(properties, "max_bytes", max_bytes_prop()),
        "additionalProperties" => false
      },
      "annotations" => %{"readOnlyHint" => true}
    }
  end

  @doc """
  Runs a tool. `opts` needs `:base_url` (absolute, the plug's URL) for `panel_url`.
  An error message becomes an `isError` tool result.
  """
  @spec call(String.t(), term(), opts()) ::
          {:ok, %{String.t() => Json.json()}} | {:error, String.t()} | :unknown_tool
  def call(name, arguments, opts) when is_binary(name) do
    case Enum.find(list(), &(&1["name"] == name)) do
      nil -> :unknown_tool
      definition -> run(name, definition, arguments, opts)
    end
  end

  def call(_name, _arguments, _opts), do: :unknown_tool

  defp run(name, definition, arguments, opts) do
    with {:ok, args} <- check_args(arguments, definition),
         {:ok, cap} <- cap_arg(args, opts),
         {:ok, result} <- execute(name, args, opts) do
      {:ok, Cap.apply(name, Json.safe(result), cap, Map.get(args, "offset"))}
    end
  end

  defp execute("list_pages", args, opts) do
    with {:ok, path} <- string_arg(args, "path"),
         {:ok, prefix} <- string_arg(args, "path_prefix"),
         :ok <- exclusive(path, prefix),
         {:ok, label} <- string_arg(args, "label"),
         {:ok, view} <- string_arg(args, "view"),
         {:ok, verbose} <- bool_arg(args, "verbose"),
         {:ok, since} <- since_arg(args),
         {:ok, limit} <- int_arg(args, "limit", 10, 1, 50),
         {:ok, offset} <- offset_arg(args) do
      filter = PageLookup.filter(path: path, path_prefix: prefix) ++ since ++ label_filter(label)
      pages = pages(filter, view, verbose, limit, offset)

      rows = Enum.map(pages, &Map.put(&1, :panel_url, panel_url(opts, &1.sid)))

      {:ok, %{"pages" => rows, "project_root" => project_root(opts)}}
    end
  end

  defp execute("page_summary", args, opts) do
    with {:ok, verbose} <- bool_arg(args, "verbose"),
         {:ok, sid} <- resolve(args) do
      case Report.summary(sid, verbose: verbose) do
        nil ->
          {:error, no_page()}

        summary ->
          {:ok,
           summary
           |> drop_owner(:session, verbose)
           |> Map.merge(%{panel_url: panel_url(opts, sid), project_root: project_root(opts)})}
      end
    end
  end

  defp execute("page_report", args, opts) do
    with {:ok, sid} <- resolve(args) do
      url = panel_url(opts, sid)

      case Report.markdown(sid, panel_url: url) do
        nil -> {:error, no_page()}
        markdown -> {:ok, %{sid: sid, panel_url: url, markdown: markdown}}
      end
    end
  end

  # A live read of the host LiveView, in a task with a timeout (AssignsShape).
  defp execute("page_assigns_shape", args, opts) do
    with {:ok, requested} <- resolve(args),
         {:ok, offset} <- offset_arg(args) do
      {sid, note} = live_page(requested, args)

      case AssignsShape.read(sid, Keyword.get(opts, :assigns_timeout, 2_000)) do
        {:ok, shape} ->
          shape = Map.update!(shape, :assigns, &Enum.drop(&1, offset))
          result = Map.merge(shape, %{sid: sid, panel_url: panel_url(opts, sid)})
          {:ok, result |> put_note(note) |> navigation_warning(session_path(sid))}

        {:error, :timeout} ->
          {:error, "Reading the assigns timed out: the LiveView is busy. Try again in a moment."}

        {:error, :no_live_view} ->
          {:error,
           "The page has no LiveView (a dead render only, e.g. a controller page or a curl " <>
             "capture): there are no assigns to read."}

        {:error, :gone} ->
          {:error,
           "The LiveView is gone (tab closed or navigated away): open the page in a browser, " <>
             "then call page_assigns_shape again (assigns are read live)."}
      end
    end
  end

  defp execute("compare_pages", args, opts) do
    with {:ok, before_sid} <- sid_arg(args, "before", true),
         {:ok, after_sid} <- sid_arg(args, "after", false),
         {:ok, path} <- string_arg(args, "path"),
         :ok <- after_xor_path(after_sid, path),
         {:ok, after_sid} <- after_page(before_sid, after_sid, path) do
      case Report.compare(before_sid, after_sid) do
        nil ->
          {:error, "A page expired before it could be compared. " <> @no_page_hint}

        comparison ->
          in_order(comparison, opts)
      end
    end
  end

  defp execute("page_queries", args, opts) do
    with {:ok, filters} <- filter_args(args, [:callback, :event], [:span, :seq_from, :seq_to]),
         {:ok, verbose} <- bool_arg(args, "verbose"),
         {:ok, group_by} <- group_by_arg(args) do
      queries(group_by, filters, verbose, args, opts)
    end
  end

  defp execute("page_callbacks", args, opts) do
    with {:ok, filters} <- filter_args(args, [:callback, :event], []) do
      rows("callbacks", &Report.callbacks(&1, filters), args, opts, & &1)
    end
  end

  defp execute("page_telemetry", args, opts) do
    with {:ok, filters} <- filter_args(args, [:name], []),
         {:ok, kind} <- telemetry_kind_arg(args) do
      rows("events", &Report.telemetry(&1, kind ++ filters), args, opts, & &1)
    end
  end

  defp execute("page_interaction", args, opts) do
    with {:ok, event} <- string_arg(args, "event"),
         {:ok, quiet_ms} <- int_arg(args, "quiet_ms", 500, 50, 10_000),
         {:ok, sid} <- resolve(args) do
      case Report.interaction(sid, event: event, quiet_ms: quiet_ms) do
        nil -> {:error, no_event(sid, event)}
        result -> {:ok, Map.merge(result, %{sid: sid, panel_url: panel_url(opts, sid)})}
      end
    end
  end

  defp execute("page_transactions", args, opts) do
    with {:ok, limit} <- int_arg(args, "limit", 20, 1, 100),
         {:ok, offset} <- offset_arg(args),
         {:ok, sort} <- transaction_sort_arg(args),
         {:ok, locks_only} <- bool_arg(args, "locks_only"),
         {:ok, verbose} <- bool_arg(args, "verbose"),
         {:ok, sid} <- resolve(args) do
      read = Report.transactions(sid, sort: sort, verbose: verbose)
      all = locked(read, locks_only)
      shown = all |> Enum.drop(offset) |> Enum.take(limit)
      findings = Report.lock_findings(sid, limit: nil)

      {:ok,
       %{
         "sid" => sid,
         "panel_url" => panel_url(opts, sid),
         "total" => length(all),
         "returned" => length(shown),
         "findings" => Enum.take(findings, @page_findings),
         "findings_total" => length(findings),
         "note" => note(1, length(read)),
         "transactions" => Enum.map(shown, &compact_transaction(&1, verbose))
       }}
    end
  end

  defp execute("lock_conflicts", args, opts) do
    with {:ok, since} <- since_arg(args),
         {:ok, limit} <- int_arg(args, "limit", 20, 1, 50),
         {:ok, offset} <- offset_arg(args),
         {:ok, verbose} <- bool_arg(args, "verbose") do
      {all, read} = Report.lock_conflicts_read(Keyword.put(since, :limit, nil))

      shown =
        all
        |> Enum.drop(offset)
        |> Enum.take(limit)
        |> Enum.map(fn conflict ->
          %{conflict | sides: Enum.map(conflict.sides, &side(&1, conflict.seqs, verbose, opts))}
        end)

      {:ok,
       %{
         "total" => length(all),
         "returned" => length(shown),
         "note" => note(read.pages, read.transactions),
         "conflicts" => shown
       }}
    end
  end

  defp execute("page_n_plus_one", args, opts) do
    with {:ok, sid} <- resolve(args) do
      {:ok,
       %{
         "sid" => sid,
         "panel_url" => panel_url(opts, sid),
         "n_plus_one" => Report.n_plus_one(sid)
       }}
    end
  end

  defp execute("page_errors", args, opts) do
    with {:ok, limit} <- int_arg(args, "limit", 20, 1, 100),
         {:ok, offset} <- offset_arg(args),
         {:ok, sid} <- resolve(args) do
      errors = Report.errors(sid)
      shown = errors |> Enum.drop(offset) |> Enum.take(limit)

      {:ok,
       %{
         "sid" => sid,
         "panel_url" => panel_url(opts, sid),
         "total" => length(errors),
         "returned" => length(shown),
         "errors" => shown
       }}
    end
  end

  defp execute("recent_errors", args, opts) do
    with {:ok, since} <- since_arg(args),
         {:ok, limit} <- int_arg(args, "limit", 20, 1, 100),
         {:ok, offset} <- offset_arg(args) do
      all = Report.recent_errors(Keyword.put(since, :limit, nil))

      errors =
        all
        |> Enum.drop(offset)
        |> Enum.take(limit)
        |> Enum.map(&Map.put(&1, :panel_url, panel_url(opts, &1.page_sid)))

      {:ok, %{"total" => length(all), "returned" => length(errors), "errors" => errors}}
    end
  end

  defp locked(transactions, false), do: transactions

  defp locked(transactions, true),
    do: Enum.filter(transactions, &(&1.locks != [] or &1.findings != []))

  defp note(pages, transactions),
    do: "Read #{pages} page(s) and #{transactions} transaction(s). " <> @unseen

  # Without an explicit sid, a newest capture that cannot be read (a curl, a dead
  # render, a closed tab) yields to the newest page at the same path with a live
  # LiveView, and the result says which sid it read.
  defp live_page(requested, args) do
    with nil <- Map.get(args, "sid"),
         false <- AssignsShape.live?(requested),
         {:ok, filter} <- path_filter(args, requested),
         %{} = live <- find_live(filter) do
      {live.sid,
       "The newest capture (#{requested}) has no live LiveView: read the page #{live.sid} instead."}
    else
      _no_alternative -> {requested, nil}
    end
  end

  # The requested path, else the newest page's own path: never another page.
  # No path at all (the page expired meanwhile) means no alternative.
  defp path_filter(args, requested) do
    with {:ok, path} <- string_arg(args, "path"),
         path when is_binary(path) <- path || session_path(requested),
         do: {:ok, PageLookup.filter(path: path)}
  end

  defp find_live(filter) do
    filter
    |> pages(50)
    |> Enum.map(&%{sid: PageLookup.root(&1.sid)})
    |> Enum.find(&AssignsShape.live?(&1.sid))
  end

  defp put_note(result, nil), do: result
  defp put_note(result, note), do: Map.put(result, :note, note)

  # Live navigation: the LiveView read belongs to another path than the page.
  defp navigation_warning(%{live_view_path: lv_path} = result, page_path)
       when is_binary(lv_path) and is_binary(page_path) and lv_path != page_path do
    Map.put(
      result,
      :warning,
      "The tab navigated to #{lv_path}: these assigns are that LiveView's, not #{page_path}'s."
    )
  end

  defp navigation_warning(result, _page_path), do: result

  defp in_order(%{before: b, after: a} = comparison, opts) do
    case DateTime.compare(a.started_at, b.started_at) do
      :lt ->
        {:error,
         "after is older than before, so the deltas would be flipped: swap them " <>
           "(before is the earlier capture)."}

      _later ->
        {:ok,
         %{
           comparison
           | before: Map.put(b, :panel_url, panel_url(opts, b.sid)),
             after: Map.put(a, :panel_url, panel_url(opts, a.sid))
         }}
    end
  end

  # A sid argument that must be well formed and still captured.
  defp sid_arg(args, key, required?) do
    case Map.get(args, key) do
      nil when required? ->
        {:error,
         "#{key} is required: the sid of the earlier capture (page_summary or list_pages)."}

      nil ->
        {:ok, nil}

      value when is_binary(value) ->
        captured_sid(value, key)

      other ->
        {:error, page_sid_message(key, other)}
    end
  end

  defp page_sid_message(key, %{"path" => path}) when is_binary(path) do
    path = inspect(String.slice(path, 0, 200))

    "#{key}: a page sid string (from list_pages or page_summary), got an object. " <>
      "For the page at #{path}, call list_pages with path: #{path} and pass its sid" <>
      if(key == "before", do: "; to pick the after page by path, use path: #{path}.", else: ".")
  end

  defp page_sid_message(key, other),
    do:
      "#{key}: a page sid string (from list_pages or page_summary), got #{kind(other)}. " <>
        ~s(To compare by path, pass before: <sid> and path: "/posts".)

  defp captured_sid(value, key) do
    with true <- PageLookup.valid_sid?(value),
         sid when is_binary(sid) <- existing(value) do
      {:ok, sid}
    else
      _unusable ->
        {:error,
         "#{key}: no captured page with that sid (sessions are capped and expire after 10 minutes). " <>
           "Reload the page, then call page_summary for a new sid."}
    end
  end

  defp after_xor_path(after_sid, path) when is_binary(after_sid) and is_binary(path),
    do: {:error, "Use after or path, not both."}

  defp after_xor_path(_after_sid, _path), do: :ok

  defp after_page(_before_sid, after_sid, _path) when is_binary(after_sid), do: {:ok, after_sid}

  # The newest page at the path that started after `before`.
  defp after_page(before_sid, nil, path) do
    case path || session_path(before_sid) do
      nil ->
        {:error, no_page_after(nil)}

      path ->
        case pages(Keyword.merge(PageLookup.filter(path: path), since: before_sid), 1) do
          [%{sid: sid}] -> {:ok, sid}
          [] -> {:error, no_page_after(path)}
        end
    end
  end

  defp session_path(sid) do
    case Store.session(sid) do
      {:ok, session} -> session.path
      :error -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp no_page_after(path) do
    "No page captured at #{String.slice(to_string(path), 0, 200)} after before. " <>
      "Reload the page in the browser (or curl it with Accept: text/html) after your edit, then call compare_pages again."
  end

  # A sid, else an ISO 8601 timestamp.
  defp since_arg(args) do
    case Map.get(args, "since") do
      nil ->
        {:ok, []}

      value when is_binary(value) ->
        parse_since(value)

      _other ->
        {:error, since_message(false)}
    end
  end

  # A sid must still be in the Store; otherwise it may be a timestamp.
  defp parse_since(value) do
    with true <- PageLookup.valid_sid?(value),
         sid when is_binary(sid) <- existing(value) do
      {:ok, since: sid}
    else
      _not_a_live_sid -> parse_timestamp(value)
    end
  end

  defp parse_timestamp(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, since: datetime}
      {:error, _reason} -> {:error, since_message(Regex.match?(@captured_sid_shape, value))}
    end
  end

  defp since_message(true),
    do:
      "since: that sid is no longer captured (sessions are capped and expire). " <>
        "Pass its started_at (ISO 8601, such as 2026-11-11T10:00:00Z) instead; " <>
        "accepted: a captured page sid or an ISO 8601 timestamp."

  defp since_message(false),
    do:
      "since: that is not a captured page sid or an ISO 8601 time. Pass a sid from " <>
        "list_pages or a timestamp such as 2026-11-11T10:00:00Z."

  defp label_filter(nil), do: []
  defp label_filter(label), do: [label: label]

  defp exclusive(path, prefix) when is_binary(path) and is_binary(prefix),
    do: {:error, "Use path or path_prefix, not both."}

  defp exclusive(_path, _prefix), do: :ok

  # A Store that is restarting (its tables missing) holds no pages.
  defp pages(filter, limit), do: pages(filter, nil, true, limit, 0)

  defp pages(filter, view, verbose, limit, offset) do
    all = Label.inherit(Store.sessions())
    by_parent = live_views_by_parent(all)

    all
    |> Report.sessions_in(filter)
    |> reject_mounts(all)
    |> view_matches(view, by_parent)
    |> Enum.drop(offset)
    |> Enum.take(limit)
    |> with_live_views(by_parent, verbose)
    |> Enum.map(&drop_owner(&1, nil, verbose))
  rescue
    ArgumentError -> []
  end

  defp view_matches(pages, nil, _by_parent), do: pages

  defp view_matches(pages, view, by_parent) do
    Enum.filter(pages, fn page ->
      view_name(page.view) == view or
        Enum.any?(Map.get(by_parent, page.sid, []), &(view_name(&1.view) == view))
    end)
  end

  # Compared as strings: a view name from the agent never becomes an atom.
  defp view_name(nil), do: nil
  defp view_name(view), do: inspect(view)

  defp drop_owner(map, nil, true), do: map
  defp drop_owner(map, nil, false), do: Map.delete(map, :owner)

  defp drop_owner(map, key, verbose) when is_map_key(map, key),
    do: Map.update!(map, key, &drop_owner(&1, nil, verbose))

  defp drop_owner(map, _key, _verbose), do: map

  defp queries(nil, filters, verbose, args, opts),
    do: rows("queries", &Report.queries(&1, filters), args, opts, &compact(&1, verbose))

  defp queries(by, filters, _verbose, args, opts) do
    # `sort` does not apply to groups, but a bad value is still an error.
    with {:ok, limit} <- int_arg(args, "limit", 50, 1, 200),
         {:ok, offset} <- offset_arg(args),
         {:ok, _sort} <- sort_arg(args),
         {:ok, sid} <- resolve(args) do
      groups = Report.query_groups(sid, by, filters)
      shown = groups |> Enum.drop(offset) |> Enum.take(limit)

      {:ok,
       %{
         "sid" => sid,
         "panel_url" => panel_url(opts, sid),
         "total" => length(groups),
         "queries_total" => groups |> Enum.map(& &1.count) |> Enum.sum(),
         "returned" => length(shown),
         "groups" => shown
       }}
    end
  end

  defp rows(key, reader, args, opts, shape) do
    with {:ok, limit} <- int_arg(args, "limit", 50, 1, 200),
         {:ok, offset} <- offset_arg(args),
         {:ok, sort} <- sort_arg(args),
         {:ok, sid} <- resolve(args) do
      all = sid |> reader.() |> sort_rows(sort)
      shown = all |> Enum.drop(offset) |> Enum.take(limit)

      {:ok,
       %{
         "sid" => sid,
         "panel_url" => panel_url(opts, sid),
         "total" => length(all),
         "returned" => length(shown),
         key => Enum.map(shown, shape)
       }}
    end
  end

  @compact_keys ~w(seq sid span callback message event origin caller duration_us rows source n_plus_one? noise transaction txn lock error)a
  @sql_preview 160

  defp compact(row, true), do: row

  defp compact(row, false) do
    sql = Truncate.prefix(row.sql || "", @sql_preview)

    row
    |> Map.take(@compact_keys)
    |> Map.merge(%{sql: row.sql && sql, sql_truncated: is_binary(row.sql) and sql != row.sql})
  end

  # A transaction's findings are told in full once, beside the rows.
  defp compact_transaction(transaction, true), do: transaction

  defp compact_transaction(transaction, false) do
    seqs = Enum.flat_map(transaction.findings, & &1.seqs)
    findings = Enum.map(transaction.findings, &Map.take(&1, [:kind, :certain, :seqs]))

    compact_locks(%{transaction | findings: findings}, seqs, @transaction_locks)
  end

  defp compact_locks(%{locks: locks} = item, seqs, max) do
    shown = Enum.filter(locks, &(&1.order <= max or &1.seq in seqs))

    item
    |> Map.merge(%{locks: Enum.map(shown, &compact_lock/1), locks_total: length(locks)})
  end

  defp compact_lock(lock) do
    sql = cut(lock.sql)

    lock
    |> Map.merge(%{sql: sql, rows: cut(lock.rows)})
    |> Map.put(:sql_truncated, sql != lock.sql)
  end

  defp cut(nil), do: nil
  defp cut(text), do: Truncate.prefix(text, @sql_preview)

  defp side(side, seqs, verbose, opts) do
    side
    |> compact_side(seqs, verbose)
    |> Map.put(:panel_url, panel_url(opts, side.page_sid))
  end

  defp compact_side(side, _seqs, true), do: side
  defp compact_side(side, seqs, false), do: compact_locks(side, seqs, @side_locks)

  defp transaction_sort_arg(args) do
    case Map.get(args, "sort", "time") do
      name when is_map_key(@transaction_sorts, name) -> {:ok, @transaction_sorts[name]}
      _other -> {:error, "sort: one of time, longest or idle."}
    end
  end

  # Filters as Report options: strings stay strings (never atoms), integers
  # are non-negative.
  @telemetry_kinds %{"span" => :span, "exception" => :exception, "point" => :point}

  defp telemetry_kind_arg(args) do
    case Map.get(args, "kind") do
      nil ->
        {:ok, []}

      kind when is_map_key(@telemetry_kinds, kind) ->
        {:ok, [kind: Map.fetch!(@telemetry_kinds, kind)]}

      other ->
        {:error, "kind: one of span, exception or point, got #{inspect(other, limit: 5)}."}
    end
  end

  defp filter_args(args, strings, integers) do
    with {:ok, text} <- collect(args, strings, &string_arg/2),
         {:ok, numbers} <- collect(args, integers, &filter_int/2) do
      {:ok, text ++ numbers}
    end
  end

  defp collect(args, keys, reader) do
    Enum.reduce_while(keys, {:ok, []}, fn key, {:ok, acc} ->
      case reader.(args, Atom.to_string(key)) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, value} -> {:cont, {:ok, [{key, value} | acc]}}
        {:error, _message} = error -> {:halt, error}
      end
    end)
  end

  defp filter_int(args, key) do
    case Map.get(args, key) do
      nil -> {:ok, nil}
      value when is_integer(value) and value >= 0 -> {:ok, value}
      other -> {:error, "#{key}: a non-negative integer, got #{int_got(other)}."}
    end
  end

  defp sort_rows(rows, "order"), do: rows

  # Slowest first, rows without a duration last.
  defp sort_rows(rows, "slowest") do
    {timed, untimed} = Enum.split_with(rows, &is_integer(&1.duration_us))
    Enum.sort_by(timed, & &1.duration_us, :desc) ++ untimed
  end

  # A connected mount belongs to its request's page (see `PageLookup.newest/1`).
  defp reject_mounts(sessions, all) do
    request_sids = for %{kind: :request, sid: sid} <- all, into: MapSet.new(), do: sid

    Enum.reject(sessions, fn page ->
      page.kind == :live_view and is_binary(page.parent) and page.parent in request_sids
    end)
  end

  @live_views_cap 10

  # The LiveViews a request's sid covers: the ones `Report` reads with it (the
  # connected mount, joined by `parent`), oldest first. A navigated LiveView
  # (parent is a LiveView) is its own row and is not listed here. One Store
  # read serves every row.
  defp live_views_by_parent(all) do
    all
    |> Enum.filter(&(&1.kind == :live_view and is_binary(&1.parent)))
    |> Enum.sort_by(& &1.started_at)
    |> Enum.group_by(& &1.parent)
  end

  defp with_live_views(pages, by_parent, verbose) do
    Enum.map(pages, fn
      %{kind: :request, sid: sid} = page ->
        {shown, cut} = by_parent |> Map.get(sid, []) |> Enum.split(@live_views_cap)
        page = Map.put(page, :live_views, Enum.map(shown, &live_view(&1, verbose)))
        maybe_more(page, cut)

      page ->
        page
    end)
  end

  defp maybe_more(page, []), do: page
  defp maybe_more(page, cut), do: Map.put(page, :live_views_more, length(cut))

  defp live_view(session, verbose) do
    row = %{
      sid: session.sid,
      view: session.view,
      path: session.path,
      label: session.label,
      started_at: DateTime.from_unix!(session.started_at, :microsecond),
      events: session.count
    }

    drop_owner(Map.put(row, :owner, session.owner), nil, verbose)
  end

  # Arguments

  defp check_args(nil, _definition), do: {:ok, %{}}

  defp check_args(args, definition) when is_map(args) and not is_struct(args) do
    known = definition |> get_in(["inputSchema", "properties"]) |> Map.keys()

    case Map.keys(args) -- known do
      [] ->
        {:ok, args}

      unknown ->
        {:error,
         "Unknown argument(s): #{Enum.map_join(unknown, ", ", &safe_key/1)}. " <>
           "Accepted: #{accepted(known)}."}
    end
  end

  defp check_args(_args, _definition), do: {:error, "arguments must be an object"}

  defp accepted([]), do: "none"
  defp accepted(known), do: known |> Enum.sort() |> Enum.join(", ")

  defp safe_key(key) when is_binary(key), do: inspect(String.slice(key, 0, 40))
  defp safe_key(key), do: inspect(key, limit: 5)

  defp string_arg(args, key) do
    case Map.get(args, key) do
      nil -> {:ok, nil}
      value when is_binary(value) -> {:ok, value}
      other -> {:error, "#{key}: #{expected(key)}, got #{kind(other)}."}
    end
    |> check_size(key)
  end

  defp expected("sid"),
    do:
      ~s(a page sid string from list_pages or page_summary; to pick a page by path, use path: "/posts")

  defp expected("path"), do: ~s(an exact request path string, such as "/posts")
  defp expected("path_prefix"), do: ~s(a path prefix string, such as "/admin")
  defp expected(_key), do: "a string"

  # What an argument was, for an error message: the type, never the value.
  defp kind(value) when is_map(value), do: "an object"
  defp kind(value) when is_list(value), do: "an array"
  defp kind(value) when is_boolean(value), do: "a boolean"
  defp kind(value) when is_number(value), do: "a number"
  defp kind(value) when is_binary(value), do: "a string"
  defp kind(_value), do: "null"

  defp check_size({:ok, value} = ok, key) when key in ["path", "path_prefix"] do
    case is_binary(value) and byte_size(value) > @max_path do
      true -> {:error, "#{key} must be at most #{@max_path} bytes"}
      false -> ok
    end
  end

  defp check_size({:ok, value} = ok, "view") do
    case is_binary(value) and byte_size(value) > 256 do
      true -> {:error, "view must be at most 256 bytes"}
      false -> ok
    end
  end

  defp check_size(result, _key), do: result

  defp offset_arg(args) do
    with {:ok, offset} <- filter_int(args, "offset"), do: {:ok, offset || 0}
  end

  # The per-call max_bytes, else the configured cap (0 and :infinity: no cap).
  defp cap_arg(args, opts) do
    case Map.get(args, "max_bytes") do
      nil ->
        {:ok, Keyword.get(opts, :max_result_bytes, @default_max_bytes)}

      0 ->
        {:ok, :infinity}

      bytes when is_integer(bytes) and bytes > 0 ->
        {:ok, bytes}

      other ->
        {:error, "max_bytes: a non-negative integer (0 for no cap), got #{int_got(other)}."}
    end
  end

  defp bool_arg(args, key) do
    case Map.get(args, key, false) do
      value when is_boolean(value) -> {:ok, value}
      other -> {:error, "#{key}: true or false, got #{kind(other)}."}
    end
  end

  defp int_arg(args, key, default, min, max) do
    case Map.get(args, key, default) do
      value when is_integer(value) and value >= min and value <= max -> {:ok, value}
      other -> {:error, "#{key}: an integer from #{min} to #{max}, got #{int_got(other)}."}
    end
  end

  # The four names are mapped explicitly: a string never becomes an atom.
  defp group_by_arg(args) do
    case Map.get(args, "group_by") do
      nil -> {:ok, nil}
      name when is_binary(name) and is_map_key(@group_by, name) -> {:ok, @group_by[name]}
      _other -> {:error, "group_by: one of #{@group_by |> Map.keys() |> Enum.join(", ")}."}
    end
  end

  defp sort_arg(args) do
    case Map.get(args, "sort", "order") do
      sort when sort in ["order", "slowest"] -> {:ok, sort}
      _other -> {:error, ~s[sort: "order" (oldest first) or "slowest" (longest first).]}
    end
  end

  # sid > path > newest page
  defp resolve(args) do
    with {:ok, sid} <- string_arg(args, "sid"),
         {:ok, path} <- string_arg(args, "path") do
      resolve_page(sid, path)
    end
  end

  defp resolve_page(nil, nil), do: found(PageLookup.newest())

  defp resolve_page(nil, path) do
    case PageLookup.newest(path: path) do
      nil -> {:error, no_page_at(path)}
      sid -> {:ok, sid}
    end
  end

  defp resolve_page(sid, _path) do
    case PageLookup.valid_sid?(sid) do
      true -> found(sid |> existing() |> root())
      false -> {:error, "sid: a page sid from list_pages ([A-Za-z0-9_-], 1 to 64 characters)."}
    end
  end

  defp existing(sid) do
    case Store.session(sid) do
      {:ok, _session} -> sid
      :error -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # An explicit mount sid reads its whole page (PageLookup.root/1).
  defp root(nil), do: nil
  defp root(sid), do: PageLookup.root(sid)

  defp found(nil), do: {:error, no_page()}
  defp found(sid), do: {:ok, sid}

  defp int_got(value) when is_integer(value), do: Integer.to_string(value)
  defp int_got(value), do: kind(value)

  # Why `page_interaction` has nothing to read: the page's events, newest first.
  @event_names 10

  defp no_event(sid, event) do
    names =
      sid
      |> Report.callbacks(callback: "handle_event")
      |> Enum.reverse()
      |> Enum.map(& &1.event)
      |> Enum.uniq()
      |> Enum.take(@event_names)

    no_event_message(names, event)
  end

  defp no_event_message([], _event),
    do:
      "No LiveView event is captured on this page: a curl or dead render capture has none. " <>
        "Open the page in a browser, trigger the event, then call again."

  defp no_event_message(_names, nil),
    do: "No LiveView event could be read on this page: call again."

  defp no_event_message(names, event),
    do:
      "No #{inspect(String.slice(event, 0, 128))} event on this page. " <>
        "Captured events: #{Enum.map_join(names, ", ", &inspect/1)}."

  defp no_page, do: "No page captured. " <> @no_page_hint

  defp no_page_at(path) do
    "No captured page at #{String.slice(path, 0, 200)}. list_pages shows the captured paths; " <>
      "a live patch keeps its LiveView's mount path. Captured data expires after 10 minutes."
  end

  defp project_root(opts), do: Keyword.get(opts, :project_root)

  defp panel_url(opts, sid), do: Keyword.get(opts, :base_url, "") <> "/panel?sid=" <> sid
end

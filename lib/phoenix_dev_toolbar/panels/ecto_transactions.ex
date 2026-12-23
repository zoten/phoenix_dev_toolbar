defmodule PhoenixDevToolbar.Panels.EctoTransactions do
  @moduledoc false
  # The Ecto tab's Transactions view (ADR 08, ADR 20): findings first, each with
  # its two sides on one time axis, then a card per transaction with a lane per
  # lock. Server rendered HTML, positions as CSS variables (percent of the axis);
  # every bar has its words beside it, the bars themselves are decoration.
  # Positions and texts come from PhoenixDevToolbar.Panels.EctoTimeline.

  use Phoenix.Component

  import PhoenixDevToolbar.Components, only: [duration: 1]

  alias PhoenixDevToolbar.Panels.EctoTimeline

  @not_seen "Not seen here: background jobs and other untracked processes, other nodes, " <>
              "foreign key and unique index locks, locks taken by triggers or functions. " <>
              "No finding does not mean no contention."

  attr :view, :any, required: true, doc: "nil or the EctoTimeline.view()"
  attr :sort, :atom, required: true
  attr :pinned, :any, required: true, doc: "the transaction a link asked for"
  attr :conflicts, :any, required: true, doc: "nil, :reading or %{read_at, items, total}"
  attr :sids, :list, required: true, doc: "the page's sids"
  attr :target, :any, required: true

  def transactions(assigns) do
    assigns = assign(assigns, :not_seen, @not_seen)

    ~H"""
    <div id="pdt-txn" class="pdt-txn">
      <%= if @view == nil or @view.total == 0 do %>
        <p id="pdt-txn-empty" class="pdt-empty">
          No transaction on this page yet. {@not_seen}
        </p>
        <.findings :if={@view != nil and @view.findings != []} view={@view} target={@target} />
        <.other_pages conflicts={@conflicts} sids={@sids} target={@target} />
      <% else %>
        <.findings :if={@view.findings != []} view={@view} target={@target} />
        <p :if={@view.findings == []} id="pdt-lock-findings-none" class="pdt-txn__note">
          {@view.no_findings_text}
        </p>
        <.other_pages conflicts={@conflicts} sids={@sids} target={@target} />
        <.controls view={@view} sort={@sort} target={@target} />
        <.legend />
        <ul id="pdt-txn-cards" class="pdt-txn__cards">
          <.card
            :for={card <- @view.cards}
            :key={card.seq}
            card={card}
            pinned?={card.seq == @pinned}
            target={@target}
          />
        </ul>
        <p :if={@view.matching > length(@view.cards)} id="pdt-txn-more" class="pdt-txn__note">
          {@view.matching - length(@view.cards)} more transactions not shown.
        </p>
        <p class="pdt-txn__note pdt-hint">{@not_seen}</p>
      <% end %>
    </div>
    """
  end

  ## Findings

  attr :view, :map, required: true
  attr :target, :any, required: true

  defp findings(assigns) do
    ~H"""
    <ul id="pdt-lock-findings" class="pdt-txn__findings" aria-label="Lock findings">
      <li
        :for={finding <- @view.findings}
        :key={finding.id}
        id={"pdt-lock-finding-#{finding.id}"}
        class={["pdt-finding", "pdt-finding--#{finding.severity}"]}
        data-pdt-row="lock-finding"
        data-pdt-kind={finding.kind}
        data-pdt-certain={to_string(finding.certain?)}
      >
        <p class="pdt-finding__head">
          <strong>{finding.id}. {finding.kind_text}</strong>
          <span class="pdt-tag">{if(finding.certain?, do: "certain", else: "likely")}</span>
          <span :if={finding.count > 1} class="pdt-tag">{finding.count} times</span>
        </p>
        <p class="pdt-finding__text">{finding.text}</p>
        <p class="pdt-finding__links">
          <button
            :for={seq <- finding.transactions}
            type="button"
            id={"pdt-lock-finding-#{finding.id}-txn-#{seq}"}
            class="pdt-button pdt-button--small"
            phx-click="goto_txn"
            phx-value-seq={seq}
            phx-target={@target}
          >
            transaction #{seq}
          </button>
          <button
            :for={seq <- finding.queries}
            type="button"
            id={"pdt-lock-finding-#{finding.id}-query-#{seq}"}
            class="pdt-button pdt-button--small"
            phx-click="goto_query"
            phx-value-seq={seq}
            phx-target={@target}
          >
            query #{seq}
          </button>
          <button
            :if={finding.figure_toggle}
            type="button"
            id={"pdt-figure-toggle-#{finding.id}"}
            class="pdt-button pdt-button--small"
            phx-click="txn_figure"
            phx-value-key={finding.figure_toggle.key}
            phx-target={@target}
            aria-expanded={to_string(finding.figure_toggle.open?)}
          >
            {toggle_text(finding.figure_toggle)}
          </button>
        </p>
        <.figure :if={finding.figure} id={finding.id} figure={finding.figure} target={@target} />
        <p :if={finding.same_as} id={"pdt-lock-finding-#{finding.id}-same"} class="pdt-hint">
          The same transactions as the figure of finding {finding.same_as}, above.
        </p>
      </li>
    </ul>
    """
  end

  defp toggle_text(%{open?: open?, sides: sides}),
    do: verb(open?) <> " " <> what(sides)

  defp verb(true), do: "hide"
  defp verb(false), do: "show"
  defp what(1), do: "the transaction"
  defp what(2), do: "the two transactions"
  defp what(_more), do: "the transactions"

  attr :id, :integer, required: true
  attr :figure, :map, required: true
  attr :target, :any, required: true

  defp figure(assigns) do
    ~H"""
    <div
      id={"pdt-figure-#{@id}"}
      class="pdt-figure pdt-chart"
      role="group"
      aria-label={"The sides of finding #{@id}, on one time axis"}
      data-pdt-shared={to_string(@figure.shared?)}
    >
      <p :if={@figure.note} id={"pdt-figure-note-#{@id}"} class="pdt-txn__note">{@figure.note}</p>
      <.axis ticks={@figure.ticks} />
      <div
        :for={side <- @figure.sides}
        :key={side.seq}
        id={"pdt-figure-#{@id}-side-#{side.seq}"}
        class="pdt-figure__side"
        data-pdt-figure-txn={side.seq}
      >
        <div class="pdt-line">
          <span class="pdt-line__label pdt-figure__name">
            <strong>{if(side.loose?, do: "query ##{side.seq}", else: "transaction ##{side.seq}")}</strong>
            <span class="pdt-figure__place" title={side.place}>{side.place}</span>
            <span class="pdt-hint">{side.outcome_text}</span>
          </span>
          <span class="pdt-track" aria-hidden="true">
            <span class="pdt-bar pdt-bar--life" style={vars(side.life)}></span>
            <.release_line release={@figure.release} />
          </span>
        </div>
        <div data-pdt-rove>
          <button
            :for={{lane, i} <- Enum.with_index(side.lanes)}
            :key={lane.order}
            type="button"
            tabindex={stop(i)}
            data-pdt-rove-item
            id={"pdt-figure-#{@id}-#{side.seq}-lock-#{lane.order}"}
            class={["pdt-line pdt-lane", lane.named? && "pdt-lane--named"]}
            phx-click="goto_query"
            phx-value-seq={lane.seq}
            phx-target={@target}
            data-pdt-figure-lock={lane.seq}
            data-pdt-letter={lane.letter}
          >
            <span class="pdt-line__label">
              <span class="pdt-lane__what">
                <span class="pdt-lane__order">{lane.order}</span>
                <span
                  :if={lane.letter}
                  class="pdt-lane__letter"
                  title="The same letter is the same row or table"
                >
                  {lane.letter}
                </span>
                <span class="pdt-lane__mode">{lane.mode_text}</span>
                <span class="pdt-lane__on" title={lane.table <> " " <> lane.row}>
                  {lane.table} {lane.row}
                </span>
              </span>
              <span class="pdt-lane__state">
                <.marks marks={lane.marks} />
                <span>{lane.at_text}, {lane.status}</span>
              </span>
            </span>
            <span class="pdt-track" aria-hidden="true">
              <span class="pdt-bar pdt-bar--life" style={vars(side.life)}></span>
              <.bars lane={lane} />
              <.release_line release={@figure.release} />
            </span>
          </button>
        </div>
      </div>
      <p :if={@figure.release} class="pdt-line">
        <span class="pdt-line__label"></span>
        <span class="pdt-track pdt-track--text">
          <span class="pdt-release__text" style={vars(@figure.release)}>{@figure.release.text}</span>
        </span>
      </p>
    </div>
    """
  end

  attr :release, :any, required: true

  defp release_line(assigns) do
    ~H"""
    <span :if={@release} class="pdt-release" style={vars(@release)}></span>
    """
  end

  ## Controls

  attr :view, :map, required: true
  attr :sort, :atom, required: true
  attr :target, :any, required: true

  defp controls(assigns) do
    ~H"""
    <div id="pdt-txn-controls" class="pdt-export pdt-filter" role="group" aria-label="Transactions">
      <span class="pdt-export__label">Sort</span>
      <button
        :for={{sort, label} <- [newest: "newest", longest: "longest", idle: "most idle"]}
        type="button"
        id={"pdt-txn-sort-#{sort}"}
        class="pdt-filter__chip pdt-filter__chip--choice"
        phx-click="txn_sort"
        phx-value-sort={sort}
        phx-target={@target}
        aria-pressed={to_string(@sort == sort)}
      >
        {label}
      </button>
      <button
        type="button"
        id="pdt-txn-locks-only"
        class="pdt-filter__chip pdt-filter__chip--choice"
        phx-click="txn_locks_only"
        phx-target={@target}
        aria-pressed={to_string(@view.locks_only?)}
      >
        with locks ({@view.with_locks})
      </button>
      <span id="pdt-txn-count" class="pdt-hint" aria-live="polite">
        {@view.matching} of {@view.total} transactions
      </span>
    </div>
    """
  end

  defp legend(assigns) do
    ~H"""
    <p id="pdt-txn-legend" class="pdt-legend">
      <span><i class="pdt-key pdt-bar--sql" aria-hidden="true"></i> SQL running</span>
      <span>
        <i class="pdt-key pdt-bar--asking" aria-hidden="true"></i>
        asking (query running, may include waiting)
      </span>
      <span><i class="pdt-key pdt-bar--held" aria-hidden="true"></i> held</span>
      <span>
        <i class="pdt-key pdt-bar--held pdt-bar--implied" aria-hidden="true"></i>
        held by a write (UPDATE, DELETE, upsert)
      </span>
    </p>
    """
  end

  ## Cards

  attr :card, :map, required: true
  attr :pinned?, :boolean, required: true
  attr :target, :any, required: true

  defp card(assigns) do
    ~H"""
    <li
      id={"pdt-txn-#{@card.seq}"}
      class={[
        "pdt-card",
        @card.outcome == :rollback && "pdt-card--error",
        @card.outcome in [:open, :lost] && "pdt-card--open",
        @pinned? && "pdt-target"
      ]}
      tabindex="-1"
      data-pdt-row="transaction"
      data-pdt-txn={@card.seq}
      data-pdt-outcome={@card.outcome}
      data-pdt-held-us={@card.held_us}
      data-pdt-idle-us={@card.idle_us}
      data-pdt-locks={@card.lock_count}
      data-pdt-target={@pinned?}
    >
      <p class="pdt-card__head">
        <strong>#{@card.seq}</strong>
        <span class="pdt-card__outcome">{@card.outcome_text}</span>
        <span class="pdt-card__held">{@card.held_text}</span>
        <span class="pdt-hint">SQL {known(@card.sql_us)} · idle {known(@card.idle_us)}</span>
        <button
          :if={@card.retry_of}
          type="button"
          id={"pdt-txn-#{@card.seq}-retry"}
          class="pdt-button pdt-button--small"
          phx-click="goto_txn"
          phx-value-seq={@card.retry_of}
          phx-target={@target}
        >
          retry of #{@card.retry_of}
        </button>
      </p>
      <p class="pdt-card__place">
        <span>{@card.place}</span>
        <span :if={@card.origin} class="pdt-origin">{@card.origin}</span>
      </p>
      <p :if={@card.error} class="pdt-error">{@card.error}</p>

      <p :if={@card.partial?} class="pdt-txn__note">
        The begin was not captured: times are unknown, only the order is.
      </p>

      <div class="pdt-chart">
        <.axis :if={@card.span_us} ticks={@card.ticks} />
        <div :if={@card.span_us} class="pdt-line pdt-sql-lane">
          <span class="pdt-line__label">SQL</span>
          <span class="pdt-track" data-pdt-rove>
            <button
              :for={{block, i} <- Enum.with_index(@card.blocks)}
              :key={block.seq}
              type="button"
              tabindex={stop(i)}
              data-pdt-rove-item
              id={"pdt-txn-#{@card.seq}-query-#{block.seq}"}
              class={[
                "pdt-bar pdt-bar--sql",
                block.error? && "pdt-bar--failed",
                block.control && "pdt-bar--control"
              ]}
              style={vars(block)}
              phx-click="goto_query"
              phx-value-seq={block.seq}
              phx-target={@target}
              data-pdt-block={block.seq}
              aria-label={block.label}
              title={block.label}
            ></button>
            <span :if={@card.ragged?} class="pdt-ragged" aria-hidden="true"></span>
          </span>
        </div>
        <div :if={@card.gap} class="pdt-line">
          <span class="pdt-line__label"></span>
          <span class="pdt-track pdt-track--text">
            <span
              id={"pdt-txn-#{@card.seq}-gap"}
              class="pdt-gap"
              style={vars(@card.gap)}
              data-pdt-gap-us={@card.gap.us}
            >
              <span class="pdt-gap__text">{@card.gap.text}</span>
            </span>
          </span>
        </div>
        <div :if={@card.lanes != []} data-pdt-rove>
          <button
            :for={{lane, i} <- Enum.with_index(@card.lanes)}
            :key={lane.order}
            type="button"
            tabindex={stop(i)}
            data-pdt-rove-item
            id={"pdt-txn-#{@card.seq}-lock-#{lane.order}"}
            class={["pdt-line pdt-lane", lane.marks != [] && "pdt-lane--named"]}
            phx-click="goto_query"
            phx-value-seq={lane.seq}
            phx-target={@target}
            data-pdt-row="lock"
            data-pdt-mode={lane.mode}
            data-pdt-table={lane.table}
            data-pdt-requested-us={lane.requested_us}
            data-pdt-held-us={lane.held_us}
            data-pdt-result={lane.result}
          >
            <span class="pdt-line__label">
              <span class="pdt-lane__what">
                <span class="pdt-lane__order">{lane.order}</span>
                <span class={["pdt-lane__mode", lane.implied? && "pdt-lane__mode--implied"]}>
                  {lane.mode_text}
                </span>
                <span class="pdt-lane__on" title={lane.table <> " " <> lane.row}>
                  {lane.table} {lane.row}
                </span>
              </span>
              <span class="pdt-lane__state">
                <.marks marks={lane.marks} />
                <span>{Enum.join([lane.status | lane.notes], " · ")}</span>
                <span :if={lane.requested_us == nil} class="pdt-hint">asked at an unknown time</span>
                <span :if={lane.requested_us} class="pdt-sr-only">
                  asked at {duration(lane.requested_us)} after its begin
                </span>
              </span>
            </span>
            <span class="pdt-track" aria-hidden="true">
              <.bars :if={@card.span_us} lane={lane} />
              <span :if={@card.ragged?} class="pdt-ragged"></span>
            </span>
          </button>
        </div>
      </div>
      <p :if={@card.locks_note} class="pdt-txn__note pdt-hint">{@card.locks_note}</p>
      <p :if={@card.lock_count == 0 and !@card.locks_note} class="pdt-txn__note pdt-hint">
        No locks read in its SQL.
      </p>
      <p :if={@card.crowded?} class="pdt-txn__note pdt-hint">
        Some statements are too short to show at this scale: open their query rows for the times.
      </p>
      <p :if={@card.blocks_more > 0} class="pdt-txn__note pdt-hint">
        {@card.blocks_more} more statements not drawn.
      </p>
      <p :if={@card.expandable?} class="pdt-txn__note">
        <span :if={@card.more > 0}>and {@card.more} more locks</span>
        <button
          type="button"
          id={"pdt-txn-#{@card.seq}-lanes"}
          class="pdt-button pdt-button--small"
          phx-click="txn_lanes"
          phx-value-seq={@card.seq}
          phx-target={@target}
          aria-expanded={to_string(@card.expanded?)}
        >
          {if(@card.expanded?, do: "show fewer locks", else: "show more locks")}
        </button>
      </p>
    </li>
    """
  end

  # One tab stop per group of lanes; arrow keys move inside (rove.mjs).
  defp stop(0), do: "0"
  defp stop(_index), do: "-1"

  defp known(nil), do: "unknown"
  defp known(us), do: duration(us)

  attr :ticks, :list, required: true

  defp axis(assigns) do
    ~H"""
    <div class="pdt-line pdt-axis" aria-hidden="true">
      <span class="pdt-line__label"></span>
      <span class="pdt-track">
        <span
          :for={tick <- @ticks}
          class={["pdt-tick", tick.left > 85 && "pdt-tick--end"]}
          style={"--l:#{tick.left}"}
        >
          {tick.label}
        </span>
      </span>
    </div>
    """
  end

  attr :lane, :map, required: true

  defp bars(assigns) do
    ~H"""
    <span
      :if={@lane.query_bar}
      class={[
        "pdt-bar pdt-bar--asking",
        @lane.result == :failed && "pdt-bar--failed",
        @lane.result == :none && "pdt-bar--none"
      ]}
      style={vars(@lane.query_bar)}
      data-pdt-bar="asking"
    ></span>
    <span
      :if={@lane.held_bar}
      class={[
        "pdt-bar pdt-bar--held",
        @lane.implied? && "pdt-bar--implied",
        @lane.result == :unknown && "pdt-bar--none"
      ]}
      style={vars(@lane.held_bar)}
      data-pdt-bar="held"
    ></span>
    <span :if={@lane.arrow?} class="pdt-arrow"></span>
    """
  end

  attr :marks, :list, required: true

  defp marks(assigns) do
    ~H"""
    <span :for={{level, text} <- @marks} class={["pdt-tag", "pdt-mark--#{level}"]}>{text}</span>
    """
  end

  defp vars(%{left: left, width: width}), do: "--l:#{left};--w:#{width}"
  defp vars(%{left: left}), do: "--l:#{left}"

  ## Other pages

  attr :conflicts, :any, required: true
  attr :sids, :list, required: true
  attr :target, :any, required: true

  defp other_pages(assigns) do
    ~H"""
    <div id="pdt-conflicts" class="pdt-txn__others">
      <p class="pdt-txn__note">
        <button
          type="button"
          id="pdt-conflicts-check"
          class="pdt-button pdt-button--small"
          phx-click="check_pages"
          phx-target={@target}
          disabled={@conflicts == :reading}
          aria-busy={to_string(@conflicts == :reading)}
        >
          Check other pages
        </button>
        <span class="pdt-hint">
          {conflicts_hint(@conflicts)}
        </span>
      </p>
      <%= case @conflicts do %>
        <% %{items: items} -> %>
          <ul :if={items != []} id="pdt-conflicts-list" class="pdt-txn__findings">
            <li
              :for={{conflict, n} <- Enum.with_index(items, 1)}
              id={"pdt-conflict-#{n}"}
              class={["pdt-finding", "pdt-finding--#{conflict.severity}"]}
              data-pdt-kind={conflict.kind}
              data-pdt-mine={to_string(conflict.mine?)}
            >
              <p class="pdt-finding__head">
                <strong>{EctoTimeline.kind_text(conflict.kind)}</strong>
                <span class="pdt-tag">{if(conflict.certain?, do: "certain", else: "likely")}</span>
                <span :if={conflict.mine?} class="pdt-tag">this page</span>
              </p>
              <p class="pdt-finding__text">{conflict.text}</p>
              <ul class="pdt-finding__sides">
                <li :for={side <- conflict.sides}>
                  <span>
                    {if(side.txn, do: "transaction ##{side.txn}", else: "query ##{side.seq}")} on
                    <code>{side.path || "an unknown path"}</code>
                    ({side.place})
                  </span>
                  <span :if={side.here?} class="pdt-hint">this page</span>
                  <a
                    :if={not side.here?}
                    href={"panel?sid=" <> side.page_sid}
                    target="_blank"
                    rel="noopener"
                  >
                    open its panel
                  </a>
                </li>
              </ul>
            </li>
          </ul>
        <% _not_read -> %>
      <% end %>
    </div>
    """
  end

  defp conflicts_hint(nil),
    do: "The other side of a wait or a deadlock is often another tab or user."

  defp conflicts_hint(:reading), do: "Reading every page…"
  defp conflicts_hint({:error, reason}), do: "Could not read: " <> reason

  defp conflicts_hint(%{read_at: at, found: 0}),
    do: "Read at #{at}: no lock finding on any captured page."

  defp conflicts_hint(%{read_at: at, total: 0}),
    do: "Read at #{at}: none involves another page."

  defp conflicts_hint(%{read_at: at, total: total, items: items}),
    do: "Read at #{at}: #{length(items)} of #{total} findings involving another page."
end

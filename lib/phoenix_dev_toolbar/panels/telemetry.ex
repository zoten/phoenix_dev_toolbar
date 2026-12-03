defmodule PhoenixDevToolbar.Panels.Telemetry do
  @moduledoc false
  # The Telemetry tab (ADR 18): the page's spans and events, oldest first, a
  # name filter, a Rescan button that re-resolves the attached names, and an
  # OTP 27 discovery of the names the page's LiveView emits, with pins.

  use PhoenixDevToolbar.Panel

  import PhoenixDevToolbar.Components, only: [duration: 1, row_attrs: 3]

  alias PhoenixDevToolbar.Collector
  alias PhoenixDevToolbar.PageData
  alias PhoenixDevToolbar.Panel
  alias PhoenixDevToolbar.Panels
  alias PhoenixDevToolbar.Plugins
  alias PhoenixDevToolbar.ProcessActions
  alias PhoenixDevToolbar.ProcessControls
  alias PhoenixDevToolbar.TelemetryDiscovery, as: Discovery
  alias PhoenixDevToolbar.TelemetryNames

  @dom_limit 500
  @filter_limit 128
  @rescan_timeout 5_000
  @listed_names 50
  @span_edges [:start, :stop, :exception]
  @discovery_tick_ms 1000

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     socket
     |> stream_configure(:telemetry, dom_id: &"pdt-telemetry-#{&1.seq}")
     |> assign(
       filter: "",
       upto: 0,
       rescan: nil,
       discovery: nil,
       discovered: [],
       covered: [],
       rescan_silent: false,
       tick: 0,
       rescan_again: false
     )
     |> assign_names(configured_names())}
  end

  @impl PhoenixDevToolbar.Panel
  def handle_reset(events, socket) do
    socket
    |> assign(:upto, upto(events, 0))
    |> assign_names(configured_names())
    |> restream(events)
  end

  @impl PhoenixDevToolbar.Panel
  def handle_events(events, socket) do
    filter = socket.assigns.filter

    socket
    |> assign(:upto, upto(events, socket.assigns.upto))
    |> then(fn socket ->
      events
      |> Enum.filter(&matches?(&1, filter))
      |> Enum.reduce(socket, &stream_insert(&2, :telemetry, &1, limit: -@dom_limit))
    end)
  end

  @impl Phoenix.LiveComponent
  def handle_event("filter", %{"name" => name}, socket) when is_binary(name) do
    filter = name |> String.slice(0, @filter_limit) |> String.trim()
    {:noreply, socket |> clear_notice() |> assign(:filter, filter) |> refilter()}
  end

  def handle_event("filter", _params, socket), do: {:noreply, socket}

  def handle_event("clear_filter", _params, socket),
    do: {:noreply, socket |> clear_notice() |> assign(:filter, "") |> refilter()}

  def handle_event("rescan", _params, socket), do: {:noreply, rescan(socket, false)}

  def handle_event("discover", _params, socket),
    do: {:noreply, socket |> clear_notice() |> start_discovery()}

  # Drops the list; the tick token moves on so a late tick does not refill it.
  def handle_event("clear_discovery", _params, socket) do
    :ok = Discovery.stop(self())

    {:noreply,
     assign(socket,
       discovery: nil,
       discovered: [],
       covered: [],
       tick: socket.assigns.tick + 1
     )}
  end

  def handle_event("stop_discovery", _params, socket) do
    :ok = Discovery.stop(self())
    {:noreply, read_discovery(socket)}
  end

  # By its dotted name, not its row: the list re-sorts while discovery runs.
  # Matched against the names found, so no atom comes from the client.
  def handle_event("pin", %{"name" => dotted}, socket) when is_binary(dotted),
    do: {:noreply, pin(socket, rows_named(socket, dotted))}

  def handle_event("unpin", %{"name" => dotted}, socket) when is_binary(dotted),
    do: {:noreply, unpin(socket, rows_named(socket, dotted))}

  def handle_event("pin_all", _params, socket),
    do: {:noreply, pin(socket, Enum.filter(socket.assigns.discovered, &attachable?/1))}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl PhoenixDevToolbar.Panel
  def handle_info({:discovery_tick, tick}, %{assigns: %{tick: tick}} = socket),
    do: read_discovery(socket)

  def handle_info(_message, socket), do: socket

  defp rows_named(socket, dotted),
    do: for(%{key: ^dotted} = row <- socket.assigns.discovered, do: row)

  # "Rescanned" only follows the Rescan button: a pin or unpin shows in its row.
  defp clear_notice(%{assigns: %{rescan: :done}} = socket), do: assign(socket, :rescan, nil)
  defp clear_notice(socket), do: socket

  # A pin made while a rescan runs is applied by one more rescan after it.
  defp rescan(%{assigns: %{rescan: :running}} = socket, silent?) do
    assign(socket,
      rescan_again: true,
      rescan_silent: silent? and socket.assigns.rescan_silent
    )
  end

  defp rescan(socket, silent?) do
    socket
    |> assign(rescan: :running, rescan_again: false, rescan_silent: silent?)
    |> start_async(:rescan, fn ->
      {Collector.refresh_detached(Plugins.Telemetry, @rescan_timeout), configured_names()}
    end)
  end

  # Pinned names are attached until the node restarts (ADR 18).
  defp pin(socket, []), do: socket

  defp pin(socket, rows) do
    :ok = Plugins.Telemetry.pin(Enum.map(rows, & &1.pin))
    settle(socket)
  end

  # A configured name stays attached: the refresh only drops the pinned ones.
  defp unpin(socket, []), do: socket

  defp unpin(socket, rows) do
    names = Enum.flat_map(rows, &[&1.pin | TelemetryNames.expand(&1.pin)])
    :ok = Plugins.Telemetry.unpin(Enum.uniq(names))
    settle(socket)
  end

  defp settle(socket) do
    socket
    |> clear_notice()
    |> rescan(true)
    |> attached(MapSet.new(configured_names()))
  end

  ## Discovery (OTP 27+, one on the node at a time)

  # It traces a host process: the actions policy and the protected set apply
  # (ADR 10), as for the System tab's message trace.
  defp start_discovery(socket) do
    with {:ok, pid} <- live_view_pid(socket),
         :ok <- ProcessActions.allowed(pid, ProcessControls.context(socket)),
         :ok <- Discovery.start(pid, self()) do
      read_discovery(assign(socket, :discovery, :starting))
    else
      {:error, :busy} -> discovery_error(socket, "Another panel is discovering: one at a time.")
      {:error, :dead} -> discovery_error(socket, "The page's LiveView has exited.")
      {:error, :unavailable} -> discovery_error(socket, "Discovery did not answer: try again.")
      {:error, why} when is_binary(why) -> discovery_error(socket, why)
    end
  end

  defp live_view_pid(%{assigns: %{page: %{owner: pid}}}) when is_pid(pid), do: {:ok, pid}

  defp live_view_pid(_socket),
    do: {:error, "Discovery traces the page's LiveView: none is connected."}

  # A span's :start is never attached: it counts as attached with its span.
  defp attached?(name, configured),
    do: Enum.all?(TelemetryNames.expand(name), &(&1 in configured))

  # Phoenix and VM events, and names another plugin collects, have their own
  # tabs: attaching them here would record nothing (the collector yields).
  defp covered?(%{pin: name}),
    do: TelemetryNames.denied?(name) or Collector.collected_by_other?(name, Plugins.Telemetry)

  # One row per name, and one per span: :start, :stop and :exception of a base
  # collapse into it. Attaching a span pins base ++ [:stop] (expand adds
  # :exception). Its calls are the finished ones (:stop + :exception), or the
  # :start count when larger (calls still running, or a stop not yet seen).
  defp rows(names) do
    {edges, plain} = Enum.split_with(names, fn {name, _} -> List.last(name) in @span_edges end)

    spans =
      edges
      |> Enum.group_by(&base/1, fn {name, count} -> {List.last(name), count} end)
      |> Enum.map(fn {base, counts} ->
        errors = Keyword.get(counts, :exception, 0)
        done = Keyword.get(counts, :stop, 0) + errors

        %{
          key: dotted(base),
          pin: Enum.concat(base, [:stop]),
          span?: true,
          count: max(done, Keyword.get(counts, :start, 0)),
          errors: errors
        }
      end)

    plain =
      for {name, count} <- plain,
          do: %{key: dotted(name), pin: name, span?: false, count: count, errors: 0}

    for row <- spans ++ plain,
        do: Map.merge(row, %{state: :open, detach?: false})
  end

  defp base({name, _count}), do: Enum.drop(name, -1)

  defp attachable?(row), do: row.state == :open and not row.detach?

  # One polling chain: a tick from an earlier run carries a stale token.
  defp maybe_tick(socket, true) do
    tick = socket.assigns.tick + 1

    _ =
      Panel.send_after(
        Panels.Telemetry,
        socket.assigns.id,
        {:discovery_tick, tick},
        @discovery_tick_ms
      )

    assign(socket, :tick, tick)
  end

  defp maybe_tick(socket, false), do: assign(socket, :tick, socket.assigns.tick + 1)

  defp discovery_error(socket, message), do: assign(socket, :discovery, {:error, message})

  defp read_discovery(socket) do
    case Discovery.status(self()) do
      nil ->
        assign(socket, :discovery, nil)

      %{running?: running?} = status ->
        socket = maybe_tick(socket, running?)
        configured = MapSet.new(configured_names())
        {covered, shown} = status.names |> rows() |> Enum.split_with(&covered?/1)

        socket
        |> assign(discovery: status, discovered: shown, covered: Enum.map(covered, & &1.key))
        |> attached(configured)
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(:rescan, {:ok, {:ok, names}}, socket) do
    done = if socket.assigns.rescan_silent, do: nil, else: :done
    {:noreply, socket |> assign(:rescan, done) |> assign_names(names) |> repin(names) |> again()}
  end

  def handle_async(:rescan, {:ok, {{:error, reason}, _names}}, socket),
    do: {:noreply, socket |> assign(:rescan, {:error, rescan_error(reason)}) |> again()}

  def handle_async(:rescan, {:exit, reason}, socket),
    do: {:noreply, socket |> assign(:rescan, {:error, Exception.format_exit(reason)}) |> again()}

  defp again(%{assigns: %{rescan_again: true}} = socket),
    do: rescan(socket, socket.assigns.rescan_silent)

  defp again(socket), do: socket

  defp repin(socket, names), do: attached(socket, MapSet.new(names))

  # Attached, or pinned yet left out (max_events:, exclude:): told apart once
  # no rescan is pending, so a pin being applied is not reported as dropped.
  # `detach?`: the row's name is a pin, so the Detach button applies; a name
  # attached by configuration has no action.
  defp attached(socket, configured) do
    pins = Plugins.Telemetry.pins()
    settled? = socket.assigns.rescan != :running

    rows =
      for row <- socket.assigns.discovered do
        detach? = Enum.any?(TelemetryNames.expand(row.pin), &(&1 in pins))

        state =
          cond do
            attached?(row.pin, configured) -> :attached
            settled? and detach? -> :held
            true -> :open
          end

        %{row | state: state, detach?: detach?}
      end

    assign(socket, :discovered, rows)
  end

  defp rescan_error(:not_attached), do: "the Telemetry plugin is not attached"
  defp rescan_error(:init_failed), do: "the plugin's options failed, see the server log"
  defp rescan_error(:crashed), do: "the refresh crashed, see the server log"
  defp rescan_error(:timeout), do: "it is still running, try again in a moment"

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id="pdt-telemetry">
      <div class="pdt-snapshot-bar">
        <form
          id="pdt-telemetry-filter"
          phx-change="filter"
          phx-submit="filter"
          phx-target={@myself}
        >
          <label for="pdt-telemetry-name" class="pdt-hint">Name</label>
          <input
            id="pdt-telemetry-name"
            name="name"
            type="text"
            value={@filter}
            maxlength="128"
            placeholder="my_app.checkout"
            autocomplete="off"
            spellcheck="false"
            phx-debounce="200"
          />
        </form>
        <details id="pdt-telemetry-attached" class="pdt-details pdt-telemetry__attached">
          <summary>{@attached_count} names attached</summary>
          <ul id="pdt-telemetry-attached-names" class="pdt-telemetry__names">
            <li :for={name <- @attached_names}><code>{name}</code></li>
          </ul>
          <p :if={@attached_more > 0} class="pdt-hint">and {@attached_more} more</p>
        </details>
        <span :if={@other_count > 0} id="pdt-telemetry-attached-other" class="pdt-hint">
          {@other_count} shown in other tabs
        </span>
        <button
          id="pdt-telemetry-rescan"
          type="button"
          class="pdt-button pdt-button--small"
          phx-click="rescan"
          phx-target={@myself}
          disabled={@rescan == :running}
          title="Find names attached since boot, and read the metrics module again"
        >
          Rescan
        </button>
        <span :if={@rescan == :done} id="pdt-telemetry-rescan-done" class="pdt-hint" role="status">
          Rescanned
        </span>
        <span
          :if={match?({:error, _}, @rescan)}
          id="pdt-telemetry-rescan-error"
          class="pdt-error"
          role="alert"
        >
          Rescan failed: {elem(@rescan, 1)}
        </span>
      </div>
      <.discovery
        discovery={@discovery}
        discovered={@discovered}
        covered={@covered}
        live_view?={is_pid(@page.owner)}
        target={@myself}
      />
      <h3 id="pdt-telemetry-events-heading" class="pdt-telemetry__heading">Events</h3>
      <ul id="pdt-telemetry-events" class="pdt-list" phx-update="stream">
        <li id="pdt-telemetry-empty" class="pdt-list__empty">
          <%= if @filter == "" do %>
            No telemetry events yet. Only events fired in this page's processes, or in tasks
            they started, are shown.
          <% else %>
            No events match <code>{@filter}</code>.
            <button
              id="pdt-telemetry-filter-clear"
              type="button"
              class="pdt-button pdt-button--small"
              phx-click="clear_filter"
              phx-target={@myself}
            >
              Clear filter
            </button>
          <% end %>
        </li>
        <li
          :for={{id, event} <- @streams.telemetry}
          id={id}
          class={["pdt-row", event.kind == :exception && "pdt-row--error"]}
          {row_attrs("telemetry", event,
            "data-pdt-kind": Atom.to_string(event.kind),
            "data-pdt-name": dotted(event.data.name),
            "data-pdt-error": event.kind == :exception
          )}
        >
          <div class="pdt-row__head">
            <code>{dotted(event.data.name)}</code>
            <span class="pdt-time">{if(event.duration, do: duration(event.duration))}</span>
          </div>
          <div class="pdt-row__meta">
            <span class="pdt-tag">{kind_label(event.kind)}</span>
            <span :for={{key, value} <- Enum.sort(event.data.measurements)} class="pdt-tag">
              {key}={value}
            </span>
          </div>
          <pre :if={event.data[:error]} class="pdt-error">{event.data.error}</pre>
          <details :if={event.data.metadata != %{}} class="pdt-details">
            <summary>metadata</summary>
            <dl>
              <%= for {key, value} <- Enum.sort_by(event.data.metadata, &to_string(elem(&1, 0))) do %>
                <dt>{key}</dt>
                <dd><code>{value}</code></dd>
              <% end %>
            </dl>
          </details>
          <details :if={event.data[:stacktrace] not in [nil, []]} class="pdt-details">
            <summary>stacktrace</summary>
            <pre>{Enum.join(event.data.stacktrace, "\n")}</pre>
          </details>
        </li>
      </ul>
    </div>
    """
  end

  attr :discovery, :any, required: true
  attr :discovered, :list, required: true
  attr :covered, :list, required: true
  attr :live_view?, :boolean, required: true
  attr :target, :any, required: true

  defp discovery(assigns) do
    ~H"""
    <div id="pdt-telemetry-discovery" class="pdt-snapshot-bar">
      <%= cond do %>
        <% not Discovery.available?() -> %>
          <span id="pdt-telemetry-discovery-off" class="pdt-hint">
            Event discovery needs OTP 27 or later (trace sessions).
          </span>
        <% not @live_view? -> %>
          <span id="pdt-telemetry-discovery-off" class="pdt-hint">
            Event discovery traces the page's LiveView: none is connected.
          </span>
        <% running?(@discovery) -> %>
          <span id="pdt-telemetry-discovery-running" class="pdt-hint" role="status">
            Discovering events: use the page ({div(@discovery.left_ms, 1000)} s left)
          </span>
          <button
            id="pdt-telemetry-discovery-stop"
            type="button"
            class="pdt-button pdt-button--small"
            phx-click="stop_discovery"
            phx-target={@target}
          >
            Stop
          </button>
        <% true -> %>
          <button
            id="pdt-telemetry-discover"
            type="button"
            class="pdt-button pdt-button--small"
            phx-click="discover"
            phx-target={@target}
            title="Trace which :telemetry events the page's LiveView and its tasks emit, for 30 s at most"
          >
            Discover events
          </button>
      <% end %>
      <button
        :if={@discovered != [] or @covered != [] or running?(@discovery)}
        id="pdt-telemetry-discovery-clear"
        type="button"
        class="pdt-button pdt-button--small"
        phx-click="clear_discovery"
        phx-target={@target}
      >
        Clear
      </button>
      <details
        :if={@covered != []}
        id="pdt-telemetry-discovery-covered"
        class="pdt-details pdt-telemetry__attached"
      >
        <summary>
          {covered_note(length(@covered))}
        </summary>
        <ul class="pdt-telemetry__names">
          <li :for={name <- Enum.take(@covered, listed())}><code>{name}</code></li>
        </ul>
        <p :if={length(@covered) > listed()} class="pdt-hint">
          and {length(@covered) - listed()} more
        </p>
      </details>
      <span
        :if={match?({:error, _}, @discovery)}
        id="pdt-telemetry-discovery-error"
        class="pdt-error"
        role="alert"
      >
        {elem(@discovery, 1)}
      </span>
    </div>
    <div
      :if={@discovered != []}
      id="pdt-telemetry-discovered-box"
      class="pdt-telemetry__discovered"
    >
      <ul id="pdt-telemetry-discovered" class="pdt-list">
        <li
          :for={{row, index} <- Enum.with_index(@discovered)}
          id={"pdt-telemetry-discovered-#{index}"}
          class="pdt-row"
          data-pdt-row="discovered"
          data-pdt-name={row.key}
          data-pdt-span={row.span?}
          data-pdt-count={row.count}
          data-pdt-errors={row.errors > 0 && row.errors}
          data-pdt-pinned={row.state == :attached}
          data-pdt-held={row.state == :held}
        >
          <div class="pdt-row__head">
            <code>{row.key}</code>
            <%!-- Tags that come and go stay inside one wrapper: the patch never
                 moves the button after them, and moving it would drop focus. --%>
            <span class="pdt-telemetry__tags">
              <span :if={row.span?} class="pdt-tag">span</span>
              <span class="pdt-tag">{calls(row.count)}</span>
              <span :if={row.errors > 0} class="pdt-tag pdt-tag--warn">{errors(row.errors)}</span>
              <span :if={row.state == :attached} class="pdt-tag">attached</span>
              <span :if={row.state == :held} class="pdt-tag">
                not attached: max_events or exclude
              </span>
            </span>
            <%!-- One element per row whose label flips, so keyboard focus stays on it.
                 A name attached by configuration has no action and never had one. --%>
            <button
              :if={row.detach? or row.state == :open}
              id={"pdt-telemetry-row-action-#{index}"}
              type="button"
              class="pdt-button pdt-button--small"
              phx-click={if(row.detach?, do: "unpin", else: "pin")}
              phx-value-name={row.key}
              phx-target={@target}
            >
              {if(row.detach?, do: "Detach", else: "Attach")}
            </button>
          </div>
        </li>
      </ul>
      <div :if={Enum.any?(@discovered, &attachable?/1)} class="pdt-snapshot-bar">
        <button
          id="pdt-telemetry-pin-all"
          type="button"
          class="pdt-button pdt-button--small"
          phx-click="pin_all"
          phx-target={@target}
        >
          Attach all
        </button>
        <span class="pdt-hint">Attached until the server restarts: keep them with this config.</span>
      </div>
      <details :if={to_add(@discovered) != []} class="pdt-details">
        <summary>config</summary>
        <p class="pdt-hint">Add these to events: to keep them after a restart</p>
        <pre id="pdt-telemetry-config">{config_line(@discovered)}</pre>
      </details>
    </div>
    """
  end

  defp listed, do: @listed_names

  defp covered_note(1), do: "1 more name (Phoenix, Ecto, other plugins) is shown in its own tab"

  defp covered_note(n),
    do: "#{n} more names (Phoenix, Ecto, other plugins) are shown in their own tabs"

  defp calls(1), do: "1 call"
  defp calls(count), do: "#{count} calls"

  defp errors(1), do: "1 error"
  defp errors(count), do: "#{count} errors"

  # Not attached by configuration: pins vanish at a restart.
  defp to_add(discovered),
    do: Enum.reject(discovered, &(&1.state == :attached and not &1.detach?))

  defp config_line(discovered),
    do: inspect(Enum.map(to_add(discovered), & &1.pin), limit: :infinity)

  defp running?(%{running?: true}), do: true
  defp running?(_discovery), do: false

  # The events delivered so far only (seq up to `upto`): newer ones are still
  # on their way to handle_events, reading them here would count them twice.
  defp refilter(socket) do
    upto = socket.assigns.upto

    events =
      for %{plugin: :telemetry, seq: seq} = event <- PageData.read_all(socket.assigns.page.sids),
          seq <= upto,
          do: event

    restream(socket, events)
  end

  defp restream(socket, events) do
    filter = socket.assigns.filter
    shown = Enum.filter(events, &matches?(&1, filter))
    stream(socket, :telemetry, shown, reset: true, limit: -@dom_limit)
  end

  defp upto(events, upto), do: Enum.reduce(events, upto, &max(&1.seq || 0, &2))

  defp matches?(_event, ""), do: true
  defp matches?(event, filter), do: String.contains?(dotted(event.data.name), filter)

  defp configured_names do
    case List.keyfind(Collector.plugins(), Plugins.Telemetry, 0) do
      {_plugin, %{events: events}} -> events
      nil -> []
    end
  end

  # Counts and the first names only: up to max_events names (twice that with
  # spans) would otherwise sit in the assigns. Names the collector gives to
  # another plugin are never recorded here: counted apart.
  defp assign_names(socket, names) do
    {other, mine} = Enum.split_with(names, &Collector.collected_by_other?(&1, Plugins.Telemetry))

    assign(socket,
      attached_count: length(mine),
      attached_names: mine |> Enum.take(listed()) |> Enum.map(&dotted/1),
      attached_more: max(length(mine) - listed(), 0),
      other_count: length(other)
    )
  end

  defp dotted(name), do: Enum.map_join(name, ".", &Atom.to_string/1)

  defp kind_label(:span), do: "span"
  defp kind_label(:exception), do: "exception"
  defp kind_label(:point), do: "event"
end

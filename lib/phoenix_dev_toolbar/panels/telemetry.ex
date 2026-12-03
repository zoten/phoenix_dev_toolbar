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
  @title_names 50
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
       covered: 0,
       tick: 0,
       rescan_again: false,
       pinned: MapSet.new(),
       held: MapSet.new()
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
    {:noreply, socket |> assign(:filter, filter) |> refilter()}
  end

  def handle_event("filter", _params, socket), do: {:noreply, socket}

  def handle_event("rescan", _params, socket), do: {:noreply, rescan(socket)}

  def handle_event("discover", _params, socket), do: {:noreply, start_discovery(socket)}

  def handle_event("stop_discovery", _params, socket) do
    :ok = Discovery.stop(self())
    {:noreply, read_discovery(socket)}
  end

  # By its dotted name, not its row: the list re-sorts while discovery runs.
  # Matched against the names found, so no atom comes from the client.
  def handle_event("pin", %{"name" => dotted}, socket) when is_binary(dotted) do
    names = for {name, _count} <- socket.assigns.discovered, dotted(name) == dotted, do: name
    {:noreply, pin(socket, names)}
  end

  def handle_event("pin_all", _params, socket),
    do: {:noreply, pin(socket, Enum.map(socket.assigns.discovered, &elem(&1, 0)))}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl PhoenixDevToolbar.Panel
  def handle_info({:discovery_tick, tick}, %{assigns: %{tick: tick}} = socket),
    do: read_discovery(socket)

  def handle_info(_message, socket), do: socket

  # A pin made while a rescan runs is applied by one more rescan after it.
  defp rescan(%{assigns: %{rescan: :running}} = socket), do: assign(socket, :rescan_again, true)

  defp rescan(socket) do
    socket
    |> assign(rescan: :running, rescan_again: false, held: MapSet.new())
    |> start_async(:rescan, fn ->
      {Collector.refresh_detached(Plugins.Telemetry, @rescan_timeout), configured_names()}
    end)
  end

  # Pinned names are attached until the node restarts (ADR 18).
  defp pin(socket, []), do: socket

  defp pin(socket, names) do
    :ok = Plugins.Telemetry.pin(Enum.map(names, &pin_name/1))
    rescan(socket)
  end

  defp pin_name({name, _count}), do: name
  defp pin_name(name), do: name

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
  defp covered?({name, _count}),
    do: TelemetryNames.denied?(name) or Collector.collected_by_other?(name, Plugins.Telemetry)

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
        {covered, names} = Enum.split_with(status.names, &covered?/1)

        socket
        |> assign(discovery: status, discovered: names, covered: length(covered))
        |> attached(configured)
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async(:rescan, {:ok, {:ok, names}}, socket),
    do:
      {:noreply,
       socket |> assign(:rescan, :done) |> assign_names(names) |> repin(names) |> again()}

  def handle_async(:rescan, {:ok, {{:error, reason}, _names}}, socket),
    do: {:noreply, socket |> assign(:rescan, {:error, rescan_error(reason)}) |> again()}

  def handle_async(:rescan, {:exit, reason}, socket),
    do: {:noreply, socket |> assign(:rescan, {:error, Exception.format_exit(reason)}) |> again()}

  defp again(%{assigns: %{rescan_again: true}} = socket), do: rescan(socket)
  defp again(socket), do: socket

  defp repin(socket, names), do: attached(socket, MapSet.new(names))

  # Attached, or pinned yet left out (max_events:, exclude:): told apart once
  # no rescan is pending, so a pin being applied is not reported as dropped.
  defp attached(socket, configured) do
    names = for {name, _count} <- socket.assigns.discovered, do: name
    {pinned, open} = Enum.split_with(names, &attached?(&1, configured))
    pins = MapSet.new(Plugins.Telemetry.pins())

    held =
      case socket.assigns.rescan do
        :running -> []
        _settled -> Enum.filter(open, &(&1 in pins))
      end

    assign(socket, pinned: MapSet.new(pinned), held: MapSet.new(held))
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
        <span id="pdt-telemetry-attached" class="pdt-hint" title={@attached_title}>
          {@attached_count} names attached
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
        pinned={@pinned}
        held={@held}
        live_view?={is_pid(@page.owner)}
        target={@myself}
      />
      <ul id="pdt-telemetry-events" class="pdt-list" phx-update="stream">
        <li id="pdt-telemetry-empty" class="pdt-list__empty">
          No telemetry events yet. Only events fired in this page's processes, or in tasks
          they started, are shown.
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
  attr :covered, :integer, required: true
  attr :pinned, :any, required: true
  attr :held, :any, required: true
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
      <span :if={@covered > 0} id="pdt-telemetry-discovery-covered" class="pdt-hint">
        {@covered} more names (Phoenix, Ecto, other plugins) are shown in their own tabs.
      </span>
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
          :for={{{name, count}, index} <- Enum.with_index(@discovered)}
          id={"pdt-telemetry-discovered-#{index}"}
          class="pdt-row"
          data-pdt-row="discovered"
          data-pdt-name={dotted(name)}
          data-pdt-count={count}
          data-pdt-pinned={MapSet.member?(@pinned, name)}
          data-pdt-held={MapSet.member?(@held, name)}
        >
          <div class="pdt-row__head">
            <code>{dotted(name)}</code>
            <span class="pdt-tag">{calls(count)}</span>
            <span :if={MapSet.member?(@pinned, name)} class="pdt-tag">attached</span>
            <span
              :if={MapSet.member?(@held, name)}
              class="pdt-tag"
              title="Pinned, but max_events: is full or exclude: drops it"
            >
              not attached
            </span>
            <button
              :if={not MapSet.member?(@pinned, name) and not MapSet.member?(@held, name)}
              id={"pdt-telemetry-pin-#{index}"}
              type="button"
              class="pdt-button pdt-button--small"
              phx-click="pin"
              phx-value-name={dotted(name)}
              phx-target={@target}
            >
              Attach
            </button>
          </div>
        </li>
      </ul>
      <div class="pdt-snapshot-bar">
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
      <details class="pdt-details" open>
        <summary>config</summary>
        <pre id="pdt-telemetry-config">{config_line(@discovered)}</pre>
      </details>
    </div>
    """
  end

  defp calls(1), do: "1 call"
  defp calls(count), do: "#{count} calls"

  defp config_line(discovered),
    do: "events: " <> inspect(Enum.map(discovered, &elem(&1, 0)), limit: :infinity)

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

  # A count and the first names only: up to max_events names (twice that
  # with spans) would otherwise sit in the assigns.
  defp assign_names(socket, names) do
    assign(socket,
      attached_count: length(names),
      attached_title: names |> Enum.take(@title_names) |> Enum.map_join("\n", &dotted/1)
    )
  end

  defp dotted(name), do: Enum.map_join(name, ".", &Atom.to_string/1)

  defp kind_label(:span), do: "span"
  defp kind_label(:exception), do: "exception"
  defp kind_label(:point), do: "event"
end

defmodule PhoenixDevToolbar.Panels.Telemetry do
  @moduledoc false
  # The Telemetry tab (ADR 18): the page's spans and events, oldest first, a
  # name filter and a Rescan button that re-resolves the attached names.

  use PhoenixDevToolbar.Panel

  import PhoenixDevToolbar.Components, only: [duration: 1, row_attrs: 3]

  alias PhoenixDevToolbar.Collector
  alias PhoenixDevToolbar.PageData
  alias PhoenixDevToolbar.Plugins

  @dom_limit 500
  @filter_limit 128
  @rescan_timeout 5_000
  @title_names 50

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     socket
     |> stream_configure(:telemetry, dom_id: &"pdt-telemetry-#{&1.seq}")
     |> assign(filter: "", upto: 0, rescan: nil)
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

  def handle_event("rescan", _params, %{assigns: %{rescan: :running}} = socket),
    do: {:noreply, socket}

  def handle_event("rescan", _params, socket) do
    {:noreply,
     socket
     |> assign(:rescan, :running)
     |> start_async(:rescan, fn ->
       {Collector.refresh_detached(Plugins.Telemetry, @rescan_timeout), configured_names()}
     end)}
  end

  @impl Phoenix.LiveComponent
  def handle_async(:rescan, {:ok, {:ok, names}}, socket),
    do: {:noreply, socket |> assign(:rescan, :done) |> assign_names(names)}

  def handle_async(:rescan, {:ok, {{:error, reason}, _names}}, socket),
    do: {:noreply, assign(socket, :rescan, {:error, rescan_error(reason)})}

  def handle_async(:rescan, {:exit, reason}, socket),
    do: {:noreply, assign(socket, :rescan, {:error, Exception.format_exit(reason)})}

  defp rescan_error(:not_attached), do: "the Telemetry plugin is not attached"
  defp rescan_error(:init_failed), do: "the plugin's options failed, see the server log"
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

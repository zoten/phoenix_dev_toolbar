defmodule DemoWeb.InteractionLive do
  @moduledoc false
  # A host LiveView whose events cause queries everywhere an interaction can
  # (ADR 13). Each query's SQL says where it ran. A held task announces itself
  # on the "interaction:probe" topic, then waits for `:release`.
  use Phoenix.LiveView

  @topic "interaction:probe"

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    subscribe(connected?(socket))
    {:ok, maybe_hold(socket, connected?(socket), params)}
  end

  defp subscribe(true), do: Phoenix.PubSub.subscribe(DemoWeb.PubSub, "interaction:reload")
  defp subscribe(false), do: :ok

  defp maybe_hold(socket, true, %{"mount_task" => _}), do: hold(socket, :mount_task)
  defp maybe_hold(socket, _connected?, _params), do: socket

  @impl Phoenix.LiveView
  def handle_event("reference", _params, socket) do
    query("callback_1")
    query("callback_2")
    Phoenix.PubSub.broadcast(DemoWeb.PubSub, "interaction:reload", :reload)
    {:noreply, start_async(socket, :load, fn -> query("task") end)}
  end

  def handle_event("one", _params, socket) do
    query("one")
    {:noreply, socket}
  end

  def handle_event("held", _params, socket), do: {:noreply, hold(socket, :held)}

  def handle_event("assign", _params, socket) do
    {:noreply,
     assign_async(socket, :rows, fn ->
       query("assign_task")
       {:ok, %{rows: []}}
     end)}
  end

  def handle_event("await", _params, socket) do
    fn -> query("awaited") end |> Task.async() |> Task.await()
    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_info(:reload, socket) do
    query("handle_info")
    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_async(:load, _result, socket) do
    query("handle_async")
    {:noreply, socket}
  end

  def handle_async(_held, _result, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <p>interaction</p>
    <.live_component module={DemoWeb.InteractionComponent} id="child" />
    """
  end

  defp hold(socket, name) do
    start_async(socket, name, fn ->
      Phoenix.PubSub.broadcast(DemoWeb.PubSub, @topic, {:task, self()})

      receive do
        :release -> query(Atom.to_string(name))
      end
    end)
  end

  defp query(label),
    do: DemoWeb.SQLiteRepo.query!("SELECT 1 /* #{label} */", [], stacktrace: true)
end

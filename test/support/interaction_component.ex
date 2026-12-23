defmodule DemoWeb.InteractionComponent do
  @moduledoc false
  # The LiveComponent of DemoWeb.InteractionLive: an event with its own task.
  use Phoenix.LiveComponent

  @impl Phoenix.LiveComponent
  def handle_event("load", _params, socket) do
    query("component")
    {:noreply, start_async(socket, :load, fn -> query("component_task") end)}
  end

  @impl Phoenix.LiveComponent
  def handle_async(:load, _result, socket), do: {:noreply, socket}

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <button id="component-load" phx-click="load" phx-target={@myself}>load</button>
    """
  end

  defp query(label) do
    _ = DemoWeb.SQLiteRepo.query!("SELECT 1 /* #{label} */", [], stacktrace: true)
    :ok
  end
end

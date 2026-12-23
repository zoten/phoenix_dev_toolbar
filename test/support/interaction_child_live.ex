defmodule DemoWeb.InteractionChildLive do
  @moduledoc false
  # The nested LiveView of DemoWeb.InteractionLive: its messages query.
  use Phoenix.LiveView

  @impl Phoenix.LiveView
  def mount(_params, _session, socket), do: {:ok, socket}

  @impl Phoenix.LiveView
  def handle_info({:query, label}, socket) do
    _ = DemoWeb.SQLiteRepo.query!("SELECT 1 /* #{label} */", [], stacktrace: true)
    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <p>nested</p>
    """
  end
end

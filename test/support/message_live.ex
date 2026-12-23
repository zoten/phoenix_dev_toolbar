defmodule DemoWeb.MessageLive do
  @moduledoc false
  # A host LiveView for the message tracer (ADR 19): messages of every shape,
  # sent by the test, none of which runs a query.
  use Phoenix.LiveView

  @impl Phoenix.LiveView
  def mount(_params, _session, socket), do: {:ok, assign(socket, items: [])}

  @impl Phoenix.LiveView
  def handle_info({:fill, count}, socket),
    do: {:noreply, assign(socket, items: Enum.to_list(1..count))}

  # Busy for a known time.
  def handle_info({:busy, ms}, socket) do
    receive do
    after
      ms -> {:noreply, socket}
    end
  end

  def handle_info(:crash, _socket), do: raise("handle_info crash")

  def handle_info(:leave, socket), do: {:noreply, redirect(socket, to: "/demo")}

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <p>messages</p>
    """
  end
end

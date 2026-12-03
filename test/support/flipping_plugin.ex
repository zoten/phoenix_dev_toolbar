defmodule PhoenixDevToolbar.TestPlugins.Flipping do
  @moduledoc false
  # A plugin whose init/1 starts failing once `fail!/0` is called: a refresh
  # that fails after a good attach.
  use PhoenixDevToolbar.Plugin, id: :flipping

  @flag {__MODULE__, :fail}

  def fail!, do: :persistent_term.put(@flag, true)
  def reset, do: :persistent_term.erase(@flag)

  @impl PhoenixDevToolbar.Plugin
  def init(opts) do
    case :persistent_term.get(@flag, false) do
      true -> {:error, "flipped"}
      false -> {:ok, opts}
    end
  end

  @impl PhoenixDevToolbar.Plugin
  def telemetry_events(_config), do: [[:pdt_test, :flipping]]

  @impl PhoenixDevToolbar.Plugin
  def collect(_event, _payload, _context), do: :skip
end

defmodule DemoWeb.Wallet do
  @moduledoc false
  # A row with a UUID id and an optimistic lock, of the Postgres lock tests
  # (ADR 20).

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "txn_wallets" do
    field(:balance, :integer)
    field(:lock_version, :integer, default: 1)
    timestamps()
  end
end

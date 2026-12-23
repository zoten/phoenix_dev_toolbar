defmodule DemoWeb.Account do
  @moduledoc false
  # A row with an integer id, of the Postgres lock tests (ADR 20).

  use Ecto.Schema

  schema "txn_accounts" do
    field(:balance, :integer)
  end
end

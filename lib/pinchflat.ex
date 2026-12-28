defmodule Pinchflat do
  @moduledoc """
  Pinchflat keeps the contexts that define your domain
  and business logic.

  Contexts are also responsible for managing your data, regardless
  if it comes from the database, an external API or others.
  """

  @doc "The public name of the application."
  def display_name, do: "Pinchflat+"
end

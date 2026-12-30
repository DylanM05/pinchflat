defmodule Pinchflat.Sources.SourcesQuery do
  @moduledoc """
  Query helpers for the Sources context.

  These methods are made to be one-ish liners used
  to compose queries. Each method should strive to do
  _one_ thing. These don't need to be tested as
  they are just building blocks for other functionality
  which, itself, will be tested.
  """
  import Ecto.Query, warn: false

  alias Pinchflat.Sources.Source

  # This allows the module to be aliased and query methods to be used
  # all in one go
  # usage: use Pinchflat.Sources.SourcesQuery
  defmacro __using__(_opts) do
    quote do
      import Ecto.Query, warn: false

      alias unquote(__MODULE__)
    end
  end

  def new do
    Source
  end

  def visible(search) do
    query =
      from s in Source,
        as: :source,
        join: profile in assoc(s, :media_profile),
        where: is_nil(s.marked_for_deletion_at) and is_nil(profile.marked_for_deletion_at)

    if search == "" do
      query
    else
      where(
        query,
        [s],
        fragment("instr(lower(?), lower(?)) > 0", s.custom_name, ^search) or
          fragment("instr(lower(?), lower(?)) > 0", s.collection_name, ^search)
      )
    end
  end

  def for_media_profile(media_profile_id) when is_integer(media_profile_id) do
    dynamic([s], s.media_profile_id == ^media_profile_id)
  end

  def for_media_profile(media_profile) do
    dynamic([s], s.media_profile_id == ^media_profile.id)
  end
end

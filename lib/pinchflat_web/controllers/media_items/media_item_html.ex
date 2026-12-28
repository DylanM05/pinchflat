defmodule PinchflatWeb.MediaItems.MediaItemHTML do
  use PinchflatWeb, :html

  alias Pinchflat.YtDlp.Cookies
  alias Pinchflat.YtDlp.DownloadError
  alias PinchflatWeb.Sources.SourceHTML

  embed_templates "media_item_html/*"

  @doc """
  Renders a media item form.
  """
  attr :changeset, Ecto.Changeset, required: true
  attr :action, :string, required: true

  def media_item_form(assigns)

  attr :source, :map, required: true

  defp verification_help(assigns) do
    {label, _} = List.keyfind(SourceHTML.friendly_cookie_behaviours(), assigns.source.cookie_behaviour, 1)
    assigns = assign(assigns, status: Cookies.status(), label: label)

    ~H"""
    <div class="space-y-2 text-sm">
      <p>Wait a while before retrying. If multiple videos fail, increase Sleep Interval in Settings.</p>
      <p>
        <.subtle_link href={~p"/sources/#{@source}/edit#source_cookie_behaviour"}>Cookie Behaviour</.subtle_link>
        is <strong>{@label}</strong>
        for this source.
        <span :if={@source.cookie_behaviour == :disabled}>Choose When Needed to allow a retry with cookies.</span>
      </p>
      <p>
        <code class="break-all">{Cookies.path()}</code>
        <%= case @status do %>
          <% :unreadable -> %>
            cannot be read. Check the file permissions for the user running {Pinchflat.display_name()}.
          <% :present -> %>
            contains data. If verification persists with cookies enabled, try a fresh YouTube export.
          <% status -> %>
            is {status}. To use cookies, save a YouTube cookie export here in Netscape format.
        <% end %>
      </p>
      <p>
        <.inline_link href="https://github.com/yt-dlp/yt-dlp/wiki/Extractors#exporting-youtube-cookies">
          How to export YouTube cookies
        </.inline_link>
        Keep the file private. YouTube may restrict accounts used for automated downloads.
      </p>
      <p>To retry this video, choose <strong>Actions → Force Download</strong>.</p>
    </div>
    """
  end

  def media_file_exists?(media_item) do
    !!media_item.media_filepath and File.exists?(media_item.media_filepath)
  end

  def media_type(media_item) do
    case Path.extname(media_item.media_filepath) do
      ext when ext in [".mp4", ".webm", ".mkv"] -> :video
      ext when ext in [".mp3", ".m4a", ".opus"] -> :audio
      _ -> :unknown
    end
  end
end

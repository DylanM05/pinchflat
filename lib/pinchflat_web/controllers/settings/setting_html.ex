defmodule PinchflatWeb.Settings.SettingHTML do
  use PinchflatWeb, :html

  embed_templates "setting_html/*"

  @doc """
  Renders a setting form.
  """
  attr :conn, Plug.Conn, required: true
  attr :changeset, Ecto.Changeset, required: true
  attr :action, :string, required: true

  def setting_form(assigns)

  defp permissions(%{read_library: true, read_queue: true}), do: "Status, sources, profiles and download queue"
  defp permissions(%{read_library: true}), do: "Status, sources and profiles"
  defp permissions(%{read_queue: true}), do: "Status and download queue"
  defp permissions(_), do: "Status only"

  def api_permissions(assigns) do
    ~H"""
    <label class="mr-3 inline-flex items-center gap-2 text-sm">
      <input type="checkbox" name="read_library" value="true" /> Allow the new key to read sources and profiles
    </label>
    <label class="mr-3 inline-flex items-center gap-2 text-sm">
      <input type="checkbox" name="read_queue" value="true" /> Allow the new key to read the download queue
    </label>
    """
  end

  attr :label, :string, required: true
  attr :value, :string, required: true

  def api_copy_field(assigns) do
    ~H"""
    <div x-data="{ copied: null, timer: null }" class="mt-3 flex flex-wrap items-center gap-2">
      <input
        readonly
        autocomplete="off"
        aria-label={@label}
        value={@value}
        x-ref="value"
        class="min-w-0 flex-1 rounded-lg border border-stroke bg-gray-2 px-3 py-2 font-mono text-sm text-black dark:border-strokedark dark:bg-boxdark-2 dark:text-white"
      />
      <button
        type="button"
        class="rounded-lg border border-stroke bg-white px-4 py-2 text-sm font-semibold text-black hover:border-primary dark:border-strokedark dark:bg-boxdark dark:text-white"
        @click="clearTimeout(timer); copied = await copyTextToClipboard($refs.value.value); if (copied) { timer = setTimeout(() => copied = null, 3000) } else { $refs.value.select() }"
        aria-live="polite"
        x-text="copied ? 'Copied' : 'Copy'"
      >
        Copy
      </button>
      <span x-cloak x-show="copied === false" role="alert" class="w-full text-sm text-red-600 dark:text-red-400">
        Copy failed. Copy the selected text manually.
      </span>
    </div>
    """
  end

  def apprise_server_help do
    url = "https://github.com/caronc/apprise/wiki/URLBasics"

    ~s(Paste a Discord webhook URL or another Apprise endpoint for new media and YouTube sign-in alerts. See <a href="#{url}" class="#{help_link_classes()}" target="_blank">Apprise docs</a> for more information)
  end

  def youtube_api_help do
    url = "https://github.com/DylanM05/pinchflat-plus/wiki/Generating-a-YouTube-API-key"

    ~s(API key for YouTube Data API v3. Greatly improves the accuracy of Fast Indexing. See <a href="#{url}" class="#{help_link_classes()}" target="_blank">here</a> for details on generating an API key)
  end

  def diagnostic_info_string do
    """
    - App Version: #{Pinchflat.Build.version()}
    - yt-dlp Version: #{Settings.get!(:yt_dlp_version)}
    - Apprise Version: #{Settings.get!(:apprise_version)}
    - System Architecture: #{to_string(:erlang.system_info(:system_architecture))}
    - Timezone: #{Application.get_env(:pinchflat, :timezone)}
    """
  end

  defp help_link_classes do
    "underline decoration-bodydark decoration-1 hover:decoration-white"
  end
end

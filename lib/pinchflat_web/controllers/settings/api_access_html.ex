defmodule PinchflatWeb.Settings.ApiAccessHTML do
  use PinchflatWeb, :html
  embed_templates "api_access_html/*"

  defp copy_field(assigns) do
    ~H"""
    <div x-data="{ copied: null }" class="mt-3 flex items-center gap-2">
      <input
        readonly
        autocomplete="off"
        aria-label={@label}
        value={@value}
        x-ref="value"
        class="min-w-0 flex-1 rounded-lg border border-strokedark bg-boxdark-2 px-3 py-2 font-mono text-sm text-white"
      />
      <button
        type="button"
        class="rounded-lg border border-strokedark px-4 py-2 font-semibold text-white hover:border-primary"
        @click="copied = await copyTextToClipboard($refs.value.value); if (!copied) $refs.value.select()"
        aria-live="polite"
        x-text="copied ? 'Copied' : 'Copy'"
      >
        Copy
      </button>
      <span x-cloak x-show="copied === false" role="alert">Copy failed. Copy the selected text manually.</span>
    </div>
    """
  end

  defp key_action(assigns) do
    ~H"""
    <.form for={%{}} action={~p"/settings/api-access"} method="post">
      <input type="hidden" name="action" value={@action} />
      <input type="hidden" name="key_id" value={@entry.id} />
      <input type="hidden" name="generation" value={@entry.generation} />
      <button type="submit" data-confirm={@confirm} class={["py-2 text-sm font-semibold hover:underline", @color]}>
        {@label}
      </button>
    </.form>
    """
  end
end

<p align="center">
  <img src=".github/pinchflat-plus.png" alt="Pinchflat+" width="520" />
</p>

# Pinchflat+

I wanted to be able to add a YouTube channel, grab the last 5 videos and have everything new download automatically. That way I dont have to grab the entire channel just to keep up with it.

Pinchflat+ uses [yt-dlp](https://github.com/yt-dlp/yt-dlp) to save videos from channels and playlists to your server. You can watch them in Plex, Jellyfin or Kodi, or just grab the audio and subscribe to the RSS feed in your favourite podcast app.

[Switch from Pinchflat](#switching-images) · [Wiki](https://github.com/DylanM05/pinchflat-plus/wiki) · [Configuration and maintenance](docs/operations.md) · [Releases](https://github.com/DylanM05/pinchflat-plus/releases) · [Discord](https://discord.gg/Ubqk8evHe4)

## Quick start with Docker Compose

If youre starting fresh on Linux AMD64, save this as `compose.yaml` in an empty folder. This uses the development build. If youre on ARM64, [build the image locally](docs/operations.md#build-from-source).

```yaml
services:
  pinchflat:
    image: ghcr.io/dylanm05/pinchflat-plus:dev
    restart: unless-stopped
    user: '1000:1000'
    ports:
      - '127.0.0.1:8945:8945'
    volumes:
      - ./config:/config
      - ./downloads:/downloads
```

Run `id -u` and `id -g` to get your UID and GID, then replace `1000:1000` with those numbers. Make sure that user can write to both folders. Keep `./config` on a local drive since thats where the SQLite database lives.

```sh
mkdir -p config downloads
docker compose up -d
```

Open [Pinchflat+](http://127.0.0.1:8945) on the machine running Docker. Theres no login by default, so this example only listens on localhost. If youre running it on a separate server, see [remote access](docs/operations.md#remote-access).

If you're running low on RAM, you can [set separate yt-dlp limits for downloads and background tasks](docs/operations.md#limiting-yt-dlp) or [reduce SQLite's cache size](docs/operations.md#resource-usage).

## Checking the API

If you just want to see if the container is running, use `/healthcheck`. To check that a client can connect and authenticate, use [`GET /api/v1/status`](docs/api.md). The REST API is off by default. [Upgrading from multiple keys](docs/api.md#upgrading-from-multiple-keys) resets API access and removes existing keys. Generate a key in **Config > Settings** under **API Access**. Leave it set to status only or opt in to [reading sources and profiles](docs/api.md#sources-and-profiles), [checking the download queue](docs/api.md#download-queue), or both. You don't need a YouTube API key for it.

## Discord notifications

Paste your Discord webhook URL into Settings → Apprise Server, send a test and save. You can also use [other Apprise endpoints](https://appriseit.com/services/). Keep the URL private.

Along with new media, you'll get a heads-up if YouTube asks you to sign in or verify a download. Pinchflat+ queues at most one of these alerts per hour across all sources. Check your cookies, then retry the blocked downloads under Needs attention.

## Adding your first channel

1. Go to Media Profiles and create a Media Profile. This is where you pick the quality, audio, subtitles, [thumbnails](docs/operations.md#thumbnails) and file names.
2. Go to Sources → New source and paste in the channel or playlist URL. You can filter by title or duration and skip members-only videos. You can also change settings on multiple sources at once.
3. Under Download history, pick Last X videos and enter `5`. Once the first scan finishes, it grabs the 5 newest videos that match your filters.

When the next video that matches your filters comes out, you end up with 6. It doesnt delete the oldest one to keep you at 5. If you want older files deleted, set a retention period. Changing the cutoff date can also delete files.

On Sources, search by the name you gave a source or its original channel or playlist name. Select all includes matches across every page. Changing the search clears your selection.

Click **Library size** on Home to see [what's taking up space](docs/operations.md#library-storage). Switch between **Sources** and **Media profiles** to see which ones use the most.

On Home you can see what's downloading and what's up next. If a scan finds a video that's already queued or downloading for that source, it skips adding it again. Pausing the queue lets anything already running finish.

![Example queue paused with one video still downloading and five waiting under Up next](.github/download-queue.png)

## SponsorBlock

In a media profile, choose Remove Segments and pick the categories you want cut out. Under Mark as chapters, pick the ones you want to keep and skip manually. For example, remove sponsors and keep intros and outros as chapters. Each category can go in one list.

## Docker image tags

For now, use `ghcr.io/dylanm05/pinchflat-plus` with `:dev` or `:nightly`. Both development images are for Linux AMD64.

| Tag                                     | What you get                                                                       |
| --------------------------------------- | ---------------------------------------------------------------------------------- |
| `:dev`                                  | The latest successful development build from `maintenance/baseline`.               |
| `:nightly`                              | A snapshot of `:dev` scheduled daily at 04:23 UTC.                                 |
| `:latest` or a version such as `:0.1.0` | The latest stable release or a specific version, available only after publication. |

Check [Releases](https://github.com/DylanM05/pinchflat-plus/releases) before picking a stable tag. If youre already using `ghcr.io/dylanm05/pinchflat:dev`, youre getting the same development build.

## Switching images

If you already have Pinchflat running, you dont need to set up your sources again.

1. Stop the old container. Back up the whole config folder, including hidden files like `.secret_key_base`. If you set `DATABASE_PATH` outside that folder, back up that database too. Keep the old image handy.
2. Just change the image in your existing setup. Keep your mounts, container paths, user, ports and environment variables, including `SECRET_KEY_BASE` if you set it. Dont run both containers against the same database.
3. For a published image, run `docker compose pull pinchflat` and then `docker compose up -d pinchflat`. Use your own service name if its different. Pinchflat+ runs any database migrations on startup.
4. Check `/healthcheck`, open one of your sources and play a video you already downloaded.

If you need to switch back, stop Pinchflat+, restore the backup you made in step 1 and start the old image.

## Getting help

The GitHub link in the sidebar opens this repo. To [report a bug](https://github.com/DylanM05/pinchflat-plus/issues/new/choose), include the version from Config > App Info and what you were doing. Remove tokens, cookies, webhook URLs and private feed links from any logs or screenshots first.

## About the fork

Pinchflat+ is an independently maintained fork of [Pinchflat](https://github.com/kieraneglin/pinchflat). I adapted the [original wiki](https://github.com/kieraneglin/pinchflat/wiki) for this fork. If youre setting up Pinchflat+, use the [updated instructions](https://github.com/DylanM05/pinchflat-plus/wiki/Installation).

[AGPL-3.0 licence](LICENSE) · Logo adapted from the original by [@hernandito](https://github.com/hernandito).

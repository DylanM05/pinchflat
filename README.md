<p align="center">
  <img src=".github/pinchflat-plus.png" alt="Pinchflat+" width="520" />
</p>

# Pinchflat+

Pinchflat+ follows YouTube channels and playlists and saves new videos to your server with [yt-dlp](https://github.com/yt-dlp/yt-dlp). Watch them in Plex, Jellyfin, or Kodi, or subscribe to an audio feed in your podcast app.

- Choose video quality, audio, subtitles, and file names in a media profile.
- Filter by title or duration, skip members-only videos, and manage settings across multiple sources.
- See what's downloading and what's next. Pause the queue while active downloads finish.

[Switch from Pinchflat](#switching-images) · [Configuration and maintenance](docs/operations.md) · [Releases](https://github.com/DylanM05/pinchflat-plus/releases) · [Discord](https://discord.gg/Ubqk8evHe4)

## Quick start with Docker Compose

For a new installation on **Linux AMD64**, save this as `compose.yaml` in an empty directory. It uses the **development build**. On ARM64, [build the image locally](docs/operations.md#build-from-source).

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

Replace `1000:1000` with your user's numeric UID and GID (`id -u` and `id -g`). Both directories must be writable by that user. Keep `./config` on local storage for SQLite.

```sh
mkdir -p config downloads
docker compose up -d
```

Open [Pinchflat+](http://127.0.0.1:8945) on the Docker host. The example binds to localhost because authentication is off by default. For access from another device, see [remote access](docs/operations.md#remote-access).

Create a **Media Profile**, then add a channel or playlist under **Sources**. To start with five videos, choose **Download history → Last X videos** and enter `5`. Pinchflat+ downloads the five newest matches, then every new match. It keeps the earlier downloads unless you set a retention period.

## Docker image tags

The published development images for `ghcr.io/dylanm05/pinchflat-plus` target Linux AMD64. Use `:dev` or `:nightly` until the first stable release.

| Tag                                     | What you get                                                                       |
| --------------------------------------- | ---------------------------------------------------------------------------------- |
| `:dev`                                  | The latest successful development build from `maintenance/baseline`.               |
| `:nightly`                              | A snapshot of `:dev` scheduled daily at 04:23 UTC.                                 |
| `:latest` or a version such as `:0.1.0` | The latest stable release or a specific version, available only after publication. |

Check [Releases](https://github.com/DylanM05/pinchflat-plus/releases) before choosing a stable tag. The older `ghcr.io/dylanm05/pinchflat:dev` name still receives the same development build.

## Switching images

1. Stop the existing container. Back up the entire config directory, including hidden files such as `.secret_key_base`. If `DATABASE_PATH` points elsewhere, back up that database too. Keep the old image for rollback.
2. Change only the image in your existing setup. Keep the same mounts, container paths, user, ports, and environment variables, including any `SECRET_KEY_BASE`. Run only one instance against the database.
3. For a published image, run `docker compose pull pinchflat` and then `docker compose up -d pinchflat`. Substitute your service name if it differs. Startup applies pending database migrations automatically.
4. Check `/healthcheck`, open an existing source, and play a downloaded video. To roll back, stop Pinchflat+, restore the pre-upgrade backup, and start the previous image.

## About the fork

Pinchflat+ is an independently maintained fork of [Pinchflat](https://github.com/kieraneglin/pinchflat). The [original wiki](https://github.com/kieraneglin/pinchflat/wiki) covers shared features. Use this repository's instructions for installation and updates.

[AGPL-3.0 license](LICENSE) · Logo adapted from the original by [@hernandito](https://github.com/hernandito).

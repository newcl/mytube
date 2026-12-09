# Deploy the native backend on the Mac Mini

The native package runs the API, worker, SQLite, and media storage in one
Apple Silicon process. It uses the Mac user's live browser session and is
published through the existing Mac Cloudflare Tunnel.

```text
Client
  -> Cloudflare
  -> cloudflared on the Mac
  -> http://127.0.0.1:8081
  -> native MyTube service
```

The implementation and cutover checklist is tracked in
[`native-macos-implementation-plan.md`](native-macos-implementation-plan.md).

## Build

Install the external runtime dependencies:

```bash
brew install yt-dlp ffmpeg deno
```

The package builder compiles only the Go service; yt-dlp is not embedded:

```bash
bash scripts/build-native-macos.sh
```

Output:

```text
backend/bin/mytube-darwin-arm64
```

## Install without changing traffic

Install and start the user LaunchAgent:

```bash
bash scripts/install-native-macos.sh install
```

This step:

- installs the binary under `~/Library/Application Support/MyTube/`;
- creates a mode-`0600` configuration file when one does not exist;
- migrates a legacy `.env` when present, preserving its API token, SQLite
  database, and download paths;
- runs `mytube doctor`;
- installs `com.mytube.server` as a user LaunchAgent;
- starts the service on `127.0.0.1:8081`.

It deliberately does not modify Cloudflare Tunnel configuration or DNS.

Mutable state:

```text
~/Library/Application Support/MyTube/
  mytube
  mytube.env
  mytube.db
  downloads/
```

Logs:

```text
~/Library/Logs/MyTube/server.log
```

## Service operations

```bash
bash scripts/install-native-macos.sh status
bash scripts/install-native-macos.sh start
bash scripts/install-native-macos.sh stop
bash scripts/install-native-macos.sh restart
bash scripts/install-native-macos.sh uninstall
```

Uninstalling the LaunchAgent preserves the configuration, database, downloads,
and installed binary.

Run diagnostics manually:

```bash
"$HOME/Library/Application Support/MyTube/mytube" doctor \
  --config "$HOME/Library/Application Support/MyTube/mytube.env"
```

## yt-dlp updates

The native installer sets `MYTUBE_YTDLP_PATH` to `/opt/homebrew/bin/yt-dlp`
in `mytube.env`. MyTube launches yt-dlp for each download, so new jobs pick up
Homebrew upgrades without a server restart.

### Daily upgrades

The MyTube Mac uses the [Homebrew Autoupdate extension](https://github.com/DomT4/homebrew-autoupdate)
to check for yt-dlp upgrades every day at 4:00 a.m. Mac local time. The user
LaunchAgent targets yt-dlp and sends notifications only on failure. Homebrew can
also upgrade dependencies as needed.

To recreate the job, run these commands as the macOS user who runs MyTube:

```bash
brew tap domt4/autoupdate
brew trust --command domt4/autoupdate/autoupdate
brew autoupdate start 04:00 --upgrade --only=yt-dlp --notify-on-error
```

Check the schedule and recent runs, then confirm the version MyTube is configured
to use:

```bash
brew autoupdate status
brew autoupdate logs --lines=20
bash scripts/install-native-macos.sh yt-dlp-status
```

### Manual upgrade

```bash
brew upgrade yt-dlp
bash scripts/install-native-macos.sh yt-dlp-status
```

## Browser authentication

The default native configuration uses:

```text
MYTUBE_COOKIE_BROWSER=chrome
MYTUBE_JS_RUNTIME=deno
```

### Optional private Prometheus metrics

Metrics are disabled unless both variables below are configured:

```text
MYTUBE_METRICS_BIND=<specific-private-mac-ip>:9091
MYTUBE_METRICS_TOKEN=<dedicated-random-token>
```

The metrics token must differ from `MYTUBE_TOKEN`. The bind address must be a
specific loopback or RFC1918/private IP; wildcard and public binds are rejected
at startup. For centralized homelab scraping, use the Mac address on the
VMware/private network that is reachable only from the VM. Keep the API listener
on `127.0.0.1:8081` and do not publish the metrics listener through Cloudflare.

The metrics endpoint accepts only an authorization header:

```text
Authorization: Bearer <MYTUBE_METRICS_TOKEN>
```

Query-string authentication is intentionally disabled. Store the token only in
the local service environment and the Prometheus Kubernetes Secret; never put
it in Git. The live service should not be enabled until the private Mac address,
VM reachability, firewall scope, scrape Secret, and rollback path are verified.

Product analytics use a separate SQLite database at
`<MYTUBE_STATE_DIR>/analytics.sqlite`. Override it only when necessary with
`MYTUBE_ANALYTICS_DB_PATH`. Raw validated events are retained for 90 days;
daily event-count rollups are retained. Analytics database startup failures do
not stop downloads or playback—the authenticated telemetry endpoint returns
`503` until storage is available.

The service must run as the logged-in macOS user so yt-dlp can access the
Chrome profile and macOS Keychain. On the first access, macOS may request
Keychain permission. Use a dedicated YouTube profile/account.

The service discovers `ffmpeg`, `ffprobe`, and Deno through `PATH`. Install
missing dependencies with Homebrew if `mytube doctor` reports warnings:

```bash
brew install yt-dlp ffmpeg deno
```

## Local verification

Before changing public traffic:

```bash
curl http://127.0.0.1:8081/health
```

Then enter the API token from the protected configuration into the frontend,
submit one short video, and verify:

- the job reaches `completed`;
- progress updates while downloading;
- playback succeeds;
- seeking returns `206 Partial Content`;
- restarting the LaunchAgent does not strand an active job.

## Cloudflare cutover

The Mac already runs cloudflared for `cal.elladali.com`. Add a MyTube ingress
rule to that existing tunnel:

```yaml
- hostname: mytubeapi.elladali.com
  service: http://127.0.0.1:8081
```

Keep the final catch-all rule:

```yaml
- service: http_status:404
```

Create an explicit `mytubeapi.elladali.com` DNS route to the Mac tunnel. The
explicit record overrides the wildcard that otherwise sends the hostname to
the VM tunnel.

After public health, authentication, a real download, and HTTP Range serving
are verified, scale the VM Deployment to zero. Do not delete its namespace,
PVC, PV, database, downloads, or wildcard DNS route.

Only then disable `com.mytube.cookie-refresh`, which is used solely to push
cookies to the VM deployment.

## Rollback

1. Restore `mytubeapi.elladali.com` to the VM tunnel.
2. Scale the retained k3s MyTube Deployment back to one replica.
3. Verify the Deployment, Service, Ingress, public endpoint, HTTP Range
   serving, and Prometheus metrics.

Stopping the Mac LaunchAgent does not remove its local data.

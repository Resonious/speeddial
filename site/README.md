# SpeedDial landing page, push relay & anonymous Noise relay

Static site in `public/` plus the Cloudflare Worker in `src/` (`wrangler.jsonc`),
serving both the centralized FCM push relay (`/api/push/*`) and the anonymous
end-to-end encrypted Noise relay (`/api/relay/*`, backed by the `RelayRoom`
SQLite Durable Object). Static routes are served directly from Cloudflare's asset
cache; only `/api/*` invokes the Worker.

## Anonymous Noise relay

- Health check: `curl https://speeddial.sh/api/relay/health`
  (expects `{"ok":true,"protocol":"noise-nk-v1","configured":true}`).
- WebSocket endpoint: `wss://speeddial.sh/api/relay/v1/<roomId>?role=daemon|client`.
- Requires no secrets or user accounts; `RelayRoom` only forwards opaque
  `Noise_NK_25519_ChaChaPoly_SHA256` binary frames between a daemon and its paired
  clients.
- Start a daemon with `speeddial serve --relay` (prints a terminal QR code and
  copyable `sd1_…` relay ID; re-print anytime with `speeddial relay`).

## Push notification setup (FCM)

1. In Firebase Console, create/open your project and add an Android app with
   package name `sh.speeddial.speeddial`.
2. Download `google-services.json` and place it at
   `packages/app/android/app/google-services.json` (gitignored; Gradle applies
   the Google Services plugin automatically when present and skips it when
   absent), then rebuild the Android APK.
3. Generate a Firebase Admin SDK service account JSON key (Firebase Console →
   Project Settings → Service accounts → Generate new private key) and upload
   it once as a Wrangler secret:

```bash
cd site
wrangler secret put FCM_SERVICE_ACCOUNT < path/to/service-account.json
wrangler deploy            # https://speeddial.sh (account pinned in wrangler.jsonc)
```

Verify with `curl https://speeddial.sh/api/push/health` (expects
`{"ok":true,"configured":true}`).

Run Worker unit tests locally (push + Noise relay):

```bash
node --test site/test/push.test.mjs site/test/relay.test.mjs
```

## Screenshots

`public/shots/` are the real app rendering invented data from
`packages/app/tool/showcase/main.dart` (a dressed-up `FakeDaemonClient`).

```bash
export PATH="$HOME/p/flutter-sdk/bin:$PATH"
(cd packages/app && flutter build web -t tool/showcase/main.dart -o /tmp/showcase)
(cd /tmp/showcase && python3 -m http.server 8898 &)
# tools/shoot.mjs needs playwright-core and a Playwright Chromium.
# Spec: name=WxH@scale?query?waitMs?clickX,clickY (query pairs joined by commas)
node site/tools/shoot.mjs http://127.0.0.1:8898 /tmp/shots \
  "run-dark=1440x900@2?theme=dark,session=sess-3?5000" \
  "run-light=1440x900@2?theme=light,session=sess-3?5000" \
  "done-dark=1440x900@2?theme=dark?5000" \
  "done-light=1440x900@2?theme=light?5000" \
  "phone-run=390x844@3?theme=dark,session=sess-3?5000" \
  "phone-rail=390x844@3?theme=dark,session=sess-3?5000?26,33"
for f in /tmp/shots/*.png; do magick "$f" -quality 82 "site/public/shots/$(basename "${f%.png}").webp"; done
```

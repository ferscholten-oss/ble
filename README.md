# BLE Proxy iOS — T-Embed (BRUCE-BLE)

Polls `https://ble.judasset.com.br/next`, executes jobs on the T-Embed over
BLE (service `fff0`, notify `fff1`, write `fff2`) and posts results back.
Built without a Mac: GitHub Actions (macos-latest) → unsigned `.ipa` →
SideStore signs it on-device.

## Build (GitHub Actions)

1. Create a repo on github.com (public = unlimited Actions minutes) and push
   this folder (e.g. `git init && git add . && git commit -m init && git push`).
2. Actions → "Build unsigned IPA" → download artifact `BLEProxy-ipa`.
3. On the iPhone: install **SideStore** (sidestore.io), then open the `.ipa`
   with SideStore and sign it with your Apple ID (free account, 7-day
   signature, SideStore auto-resigns in background).
4. Open BLE Proxy, paste the proxy token (server: `~/.hermes/ble_proxy_token`),
   keep the app open near the T-Embed, with the bridge on (`RF → BLE Bridge`).
5. From any Hermes session: `t_embed_queue.py enqueue "ping"` then
   `t_embed_queue.py wait <id>`.

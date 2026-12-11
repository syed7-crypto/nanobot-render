# Mimikyu 

## Router operations

- The public `GET /health` endpoint (also available at `/`) returns `200` while the local model router is running and `503` otherwise. It includes uptime and the count of configured, non-cooling-down provider hosts, and sets `Cache-Control: no-store`. In Render, set the service Health Check Path to `/health`; use the same path for Cloudflare keep-alive checks. Other public paths return `404`.
- Router statistics are available only on the container loopback at `http://127.0.0.1:11435/stats`. In Telegram, send `show router stats` (or `/routerstats`) to get the same summary. Stats include per-route request/success/error counts, average latency, cooldowns, and daily IST usage.
- The router imposes no request-rate, daily-usage, or output-token caps. Caller-supplied output-token settings are passed through unchanged. Provider-reported token usage is still tracked for visibility; estimates are used when providers omit usage details.
- `entrypoint.sh` checks GitHub and Gmail every 30 minutes from 08:00–23:59 IST and invokes nanobot only for new items. Gmail deduplication state is stored in `/root/.nanobot/gmail_seen.json`.
- Requests over 90,000 serialized characters are trimmed by removing oldest non-system chat turns. If the remaining system/developer instructions and latest turn still exceed the limit, the router returns `413`.
- If every provider fails with a transient error, the router retries the full chain up to 10 times, waiting 30, 60, 105, 150, 195, 240, 285, 330, 375, and 420 seconds before retries (36 minutes 30 seconds total backoff, plus provider request time). Retry progress and error alerts go to the dedicated Telegram alert group (`TELEGRAM_ALERT_CHAT_ID`, default `-5487426240`). After retries, the exhaustion alert goes to that group, while the `continue` prompt is returned only to the originating conversation.
- Daily counters and route statistics are stored in `/root/.nanobot/router_usage.json` and reset at midnight IST. They survive process restarts on the same filesystem; attach persistent storage in Render if they must survive instance replacement or redeploys.

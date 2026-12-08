# nanobot-render

## Router operations

- The public `GET /health` endpoint (also available at `/`) returns `200` while the local model router is running and `503` otherwise. It includes uptime and the count of configured, non-cooling-down provider hosts, and sets `Cache-Control: no-store`. In Render, set the service Health Check Path to `/health`; use the same path for Cloudflare keep-alive checks. Other public paths return `404`.
- Router statistics are available only on the container loopback at `http://127.0.0.1:11435/stats`. In Telegram, send `show router stats` (or `/routerstats`) to get the same summary. Stats include per-route request/success/error counts, average latency, cooldowns, and daily IST usage.
- Guardrails allow at most 20 requests per rolling minute, 300 requests per IST day, and 1.5 million tokens per IST day. The router sends an 80% usage warning to the configured Telegram DM and rejects requests that exceed a limit. It reserves estimated input and requested output tokens before provider calls; reported provider usage is used when available, with estimates as a fallback.
- Requests over 90,000 serialized characters are trimmed by removing oldest non-system chat turns. If the remaining system/developer instructions and latest turn still exceed the limit, the router returns `413`.
- Daily counters and route statistics are stored in `/root/.nanobot/router_usage.json` and reset at midnight IST. They survive process restarts on the same filesystem; attach persistent storage in Render if they must survive instance replacement or redeploys.
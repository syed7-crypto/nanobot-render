#!/usr/bin/env bash
set -e

mkdir -p /root/.nanobot/workspace

# 1. Sync memory from your private GitHub repo
if [ -n "$GITHUB_STATE_REPO" ] && [ -n "$GITHUB_PAT" ]; then
  REPO_URL="https://${GITHUB_PAT}@github.com/${GITHUB_STATE_REPO}.git"
  if [ ! -d "/root/.nanobot/workspace/.git" ]; then
    git clone "$REPO_URL" /root/.nanobot/workspace || git init /root/.nanobot/workspace
  else
    git -C /root/.nanobot/workspace pull --rebase || true
  fi
  git -C /root/.nanobot/workspace config user.name "mimikyu-nanobot"
  git -C /root/.nanobot/workspace config user.email "nanobot@users.noreply.github.com"

  # Auto-backup memory every 10 minutes
  (
    while true; do
      sleep 600
      cd /root/.nanobot/workspace
      if [ -n "$(git status --porcelain)" ]; then
        git add -A
        git commit -m "chore: sync memory" || true
        git push "$REPO_URL" HEAD:main || true
      fi
    done
  ) &
fi

# 1.5 Write Smart Multi-Provider Router with Cooldowns + Direct Model Pinning
cat << 'EOF' > /tmp/router.py
import os, json, time, urllib.request, urllib.error
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

FREELMAPI_KEY = os.environ.get('FREELMAPI_API_KEY', '')
NVIDIA_KEY = os.environ.get('NVIDIA_API_KEY', '')
OPENROUTER_KEY = os.environ.get('OPENROUTER_API_KEY', '')
GROQ_KEY = os.environ.get('GROQ_API_KEY', '')
VAL_PROXY = os.environ.get('VAL_PROXY_URL', '').rstrip('/')
GEMINI_KEY = os.environ.get('GEMINI_API_KEY', '')
TG_TOKEN = os.environ.get('TELEGRAM_TOKEN', '')
CHAT_ID = '1742195894'

COOLDOWN_SEC = 300
ROUTE_CONFIG_COOLDOWN_SEC = 3600
TRANSIENT_HTTP_CODES = {408, 425, 429, 500, 502, 503, 504}
ROUTE_CONFIG_HTTP_CODES = {401, 403, 404, 410}
REQUEST_FATAL_HTTP_CODES = {413, 422}
COOLDOWNS = {}      # {route_label: expire_timestamp}
last_alert = 0

def notify_tg(text):
    global last_alert
    now = time.time()
    if not TG_TOKEN or (now - last_alert) < 20:
        return
    last_alert = now
    try:
        req = urllib.request.Request(
            f'https://api.telegram.org/bot{TG_TOKEN}/sendMessage',
            data=json.dumps({'chat_id': CHAT_ID, 'text': text}).encode(),
            headers={'Content-Type': 'application/json'},
            method='POST'
        )
        urllib.request.urlopen(req, timeout=5).read()
    except Exception:
        pass

ROUTES = [
    ('FreeLLMAPI (auto)', 'https://freellmapi-instance.onrender.com/v1/chat/completions', FREELMAPI_KEY, 'auto'),
    ('Google AI Studio (gemini-3.8-flash)', f'{VAL_PROXY}/v1beta/openai/chat/completions', GEMINI_KEY, 'gemini-3.8-flash'),
    ('NVIDIA NIM (nemotron-3-ultra-550b)', 'https://integrate.api.nvidia.com/v1/chat/completions', NVIDIA_KEY, 'nvidia/nemotron-3-ultra-550b-a55b'),
    ('NVIDIA NIM (mistral-large-4)', 'https://integrate.api.nvidia.com/v1/chat/completions', NVIDIA_KEY, 'mistralai/mistral-large-4-1t-a52b'),
    ('Google AI Studio (gemini-3.5-flash-lite)', f'{VAL_PROXY}/v1beta/openai/chat/completions', GEMINI_KEY, 'gemini-3.5-flash-lite'),
    ('OpenRouter (openrouter/free)', 'https://openrouter.ai/api/v1/chat/completions', OPENROUTER_KEY, 'openrouter/free'),
    ('Groq (qwen/qwen3.8-27b)', 'https://api.groq.com/openai/v1/chat/completions', GROQ_KEY, 'qwen/qwen3.8-27b'),
]

VISION_ROUTES = [
    ('FreeLLMAPI Vision (auto)', 'https://freellmapi-instance.onrender.com/v1/chat/completions', FREELMAPI_KEY, 'auto'),
    ('Google AI Studio Vision (gemini-3.8-flash)', f'{VAL_PROXY}/v1beta/openai/chat/completions', GEMINI_KEY, 'gemini-3.8-flash'),
    ('NVIDIA NIM Vision (nemotron-3.5-super-vl)', 'https://integrate.api.nvidia.com/v1/chat/completions', NVIDIA_KEY, 'nvidia/nemotron-3.5-super-vl-120b-a12b'),
    ('NVIDIA NIM Vision (mistral-large-4)', 'https://integrate.api.nvidia.com/v1/chat/completions', NVIDIA_KEY, 'mistralai/mistral-large-4-1t-a52b'),
    ('OpenRouter (openrouter/free)', 'https://openrouter.ai/api/v1/chat/completions', OPENROUTER_KEY, 'openrouter/free'),
]

ALL_ROUTES = {m: (lbl, u, k, m) for (lbl, u, k, m) in reversed(ROUTES + VISION_ROUTES)}

class SmartRouter(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get('Content-Length', 0))
        raw_body = json.loads(self.rfile.read(length))
        for msg in raw_body.get('messages', []):
            msg.pop('reasoning_content', None)
            msg.pop('reasoning', None)

        requested_model = raw_body.get('model', 'smart-auto')
        was_streaming = bool(raw_body.get('stream'))

        if requested_model != 'smart-auto' and requested_model in ALL_ROUTES:
            active_routes = [ALL_ROUTES[requested_model]]
        else:
            has_image = any(
                isinstance(msg.get('content'), list) and any(
                    part.get('type') in ('image_url', 'image') for part in msg['content'] if isinstance(part, dict)
                )
                for msg in raw_body.get('messages', [])
            )
            pool = VISION_ROUTES if has_image else ROUTES
            now = time.time()
            active_routes = [r for r in pool if COOLDOWNS.get(r[0], 0) <= now] or pool

        last_err = b'{"error": "All providers failed"}'
        last_code = 502

        for idx, (label, url, key, model_id) in enumerate(active_routes):
            if not key or not url.startswith('http'):
                continue
            payload = dict(raw_body)
            payload['model'] = model_id
            payload['stream'] = False
            payload.pop('stream_options', None)
            if VAL_PROXY and VAL_PROXY in url:
                payload['reasoning_effort'] = 'low'

            headers = {
                'Authorization': f'Bearer {key}',
                'Content-Type': 'application/json',
                'User-Agent': 'mimikyu-nanobot/1.0'
            }
            if 'openrouter.ai' in url:
                headers['HTTP-Referer'] = 'https://github.com/syed7-crypto'
                headers['X-Title'] = 'mimikyu-nanobot'

            req_timeout = 45 if 'freellmapi-instance.onrender.com' in url else 25
            req = urllib.request.Request(url, data=json.dumps(payload).encode(), headers=headers, method='POST')
            try:
                with urllib.request.urlopen(req, timeout=req_timeout) as r:
                    resp = r.read()
                    data = json.loads(resp)
                    choice = (data.get('choices') or [{}])[0]
                    msg = choice.get('message') or {}
                    finish = choice.get('finish_reason') or ('tool_calls' if msg.get('tool_calls') else 'stop')
                    if not msg:
                        raise ValueError('Empty assistant message')

                    if was_streaming:
                        cid = data.get('id', 'chatcmpl-router')
                        created = data.get('created', int(time.time()))
                        model_used = data.get('model', model_id)
                        c1 = {'id': cid, 'object': 'chat.completion.chunk', 'created': created, 'model': model_used,
                              'choices': [{'index': 0, 'delta': msg, 'finish_reason': None}]}
                        c2 = {'id': cid, 'object': 'chat.completion.chunk', 'created': created, 'model': model_used,
                              'choices': [{'index': 0, 'delta': {}, 'finish_reason': finish}]}
                        sse = f"data: {json.dumps(c1)}\n\ndata: {json.dumps(c2)}\n\ndata: [DONE]\n\n".encode()
                        self.send_response(200)
                        self.send_header('Content-Type', 'text/event-stream')
                        self.end_headers()
                        self.wfile.write(sse)
                    else:
                        self.send_response(200)
                        self.send_header('Content-Type', 'application/json')
                        self.end_headers()
                        self.wfile.write(resp)
                    return
            except urllib.error.HTTPError as e:
                last_code = e.code
                last_err = e.read() or json.dumps({'error': f'Provider returned HTTP {e.code}'}).encode()
                if e.code in TRANSIENT_HTTP_CODES:
                    COOLDOWNS[label] = time.time() + COOLDOWN_SEC
                    pause = 'paused 5m'
                elif e.code in ROUTE_CONFIG_HTTP_CODES:
                    COOLDOWNS[label] = time.time() + ROUTE_CONFIG_COOLDOWN_SEC
                    pause = 'paused 60m; check provider configuration'
                elif e.code in REQUEST_FATAL_HTTP_CODES:
                    break
                elif e.code == 400:
                    pause = 'not paused'
                else:
                    break
                next_name = active_routes[idx + 1][0] if idx + 1 < len(active_routes) else 'none'
                notify_tg(f'⚡ {label} returned HTTP {e.code} ({pause}) → switching to {next_name}...')
                continue
            except (urllib.error.URLError, TimeoutError, OSError, ValueError) as e:
                last_code = 502
                last_err = json.dumps({'error': str(e)}).encode()
                COOLDOWNS[label] = time.time() + COOLDOWN_SEC
                next_name = active_routes[idx + 1][0] if idx + 1 < len(active_routes) else 'none'
                notify_tg(f'⚡ {label} request/response failed (paused 5m) → switching to {next_name}...')
                continue

        self.send_response(last_code)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(last_err)

    def log_message(self, *a):
        pass

if __name__ == '__main__':
    ThreadingHTTPServer(('127.0.0.1', 11435), SmartRouter).serve_forever()
EOF

# 2. Point nanobot to SmartRouter + Manual /model Presets
cat <<EOF > /root/.nanobot/config.json
{
  "providers": {
    "custom": {
      "apiKey": "router-local",
      "apiBase": "http://127.0.0.1:11435"
    }
  },
  "modelPresets": {
    "SmartAuto": {
      "provider": "custom",
      "model": "smart-auto",
      "maxTokens": 4096,
      "contextWindowTokens": 65536,
      "temperature": 0.2
    },
    "freellmapi": {
      "provider": "custom",
      "model": "auto",
      "maxTokens": 4096,
      "contextWindowTokens": 65536,
      "temperature": 0.2
    },
    "gemini-3.8": {
      "provider": "custom",
      "model": "gemini-3.8-flash",
      "maxTokens": 4096,
      "contextWindowTokens": 65536,
      "temperature": 0.2
    },
    "nemotron-550b": {
      "provider": "custom",
      "model": "nvidia/nemotron-3-ultra-550b-a55b",
      "maxTokens": 4096,
      "contextWindowTokens": 65536,
      "temperature": 0.2
    },
    "mistral-large": {
      "provider": "custom",
      "model": "mistralai/mistral-large-4-1t-a52b",
      "maxTokens": 4096,
      "contextWindowTokens": 65536,
      "temperature": 0.2
    },
    "groq-qwen": {
      "provider": "custom",
      "model": "qwen/qwen3.8-27b",
      "maxTokens": 4096,
      "contextWindowTokens": 32768,
      "temperature": 0.2
    }
  },
  "agents": {
    "defaults": {
      "modelPreset": "SmartAuto"
    }
  },
  "channels": {
    "telegram": {
      "enabled": true,
      "token": "${TELEGRAM_TOKEN}",
      "allowFrom": ["1742195894"],
      "groupPolicy": "open",
      "sendToolHints": false,
      "sendProgress": false
    },
    "websocket": {
      "enabled": false
    }
  }
}
EOF

python3 /tmp/router.py &

# 3. Keep 0.0.0.0:$PORT open for Render & Cloudflare Keep-Alive
python3 -m http.server "${PORT:-10000}" --bind 0.0.0.0 >/dev/null 2>&1 &

# 4. Write secrets to /root/.nanobot/.env (outside git workspace) so subshells & cron scripts can read them
cat <<EOF > /root/.nanobot/.env
GH_READ_TOKEN=${GH_READ_TOKEN}
TELEGRAM_TOKEN=${TELEGRAM_TOKEN}
GITHUB_GROUP_ID=-5188270404
GMAIL_GROUP_ID=-5518998671
GMAIL_USER=${GMAIL_USER}
GMAIL_APP_PASSWORD=${GMAIL_APP_PASSWORD}
EOF
chmod 600 /root/.nanobot/.env

# 5. Enable Telegram plugin and start headless gateway
nanobot plugins enable telegram || true
exec nanobot gateway
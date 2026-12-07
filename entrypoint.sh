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

# 1.5 Tiny sanitizer proxy so openrouter/free & reasoning models never crash multi-turn tool calls
python3 -c "
import json, urllib.request, urllib.error
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

class Proxy(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get('Content-Length', 0))
        body = json.loads(self.rfile.read(length))
        for msg in body.get('messages', []):
            msg.pop('reasoning_content', None)
            msg.pop('reasoning', None)
        target = 'https://openrouter.ai/api/v1' + self.path
        req = urllib.request.Request(
            target,
            data=json.dumps(body).encode(),
            headers={
                'Authorization': self.headers.get('Authorization', ''),
                'Content-Type': 'application/json',
                'HTTP-Referer': 'https://github.com/syed7-crypto',
                'X-Title': 'mimikyu-nanobot'
            },
            method='POST'
        )
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                resp = r.read()
                self.send_response(r.status)
                self.send_header('Content-Type', 'application/json')
                self.end_headers()
                self.wfile.write(resp)
        except urllib.error.HTTPError as e:
            err = e.read()
            self.send_response(e.code)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(err)
    def log_message(self, *a): pass

ThreadingHTTPServer(('127.0.0.1', 11435), Proxy).serve_forever()
" &

# 2. Configure Dynamic OpenRouter Router + Verified Groq Fallback + Telegram
cat <<EOF > /root/.nanobot/config.json
{
  "providers": {
    "openrouter": {
      "apiKey": "${OPENROUTER_API_KEY}",
      "apiBase": "http://127.0.0.1:11435"
    },
    "groq": {
      "apiKey": "${GROQ_API_KEY}",
      "apiBase": "https://api.groq.com/openai/v1"
    }
  },
  "modelPresets": {
    "OpenRouterAuto": {
      "provider": "openrouter",
      "model": "openrouter/free",
      "maxTokens": 4096,
      "contextWindowTokens": 65536,
      "temperature": 0.2
    },
    "GroqBackup": {
      "provider": "groq",
      "model": "qwen/qwen3.8-27b",
      "reasoningEffort": "none",
      "maxTokens": 2048,
      "contextWindowTokens": 16384,
      "temperature": 0.2
    }
  },
  "agents": {
    "defaults": {
      "modelPreset": "OpenRouterAuto",
      "fallbackModels": ["GroqBackup"]
    }
  },
  "channels": {
    "telegram": {
      "enabled": true,
      "token": "${TELEGRAM_TOKEN}",
      "allowFrom": ["1742195894"]
    },
    "websocket": {
      "enabled": false
    }
  }
}
EOF

# 3. Keep 0.0.0.0:$PORT open for Render & Cloudflare Keep-Alive
python3 -m http.server "${PORT:-10000}" --bind 0.0.0.0 >/dev/null 2>&1 &

# 4. Enable Telegram plugin and start headless gateway
nanobot plugins enable telegram || true
exec nanobot gateway
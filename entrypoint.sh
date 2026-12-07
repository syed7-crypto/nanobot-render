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

# 2. Configure Multi-Model Free Fallback Chain (OpenRouter + Groq) + Telegram
cat <<EOF > /root/.nanobot/config.json
{
  "providers": {
    "openrouter": {
      "apiKey": "${OPENROUTER_API_KEY}"
    },
    "groq": {
      "apiKey": "${GROQ_API_KEY}",
      "apiBase": "https://api.groq.com/openai/v1"
    }
  },
  "modelPresets": {
    "OpenRouterPrimary": {
      "provider": "openrouter",
      "model": "google/gemma-4-31b-it:free",
      "maxTokens": 4096,
      "contextWindowTokens": 65536,
      "temperature": 0.2
    },
    "OpenRouterCoding": {
      "provider": "openrouter",
      "model": "recursive/flint-v1.1:free",
      "maxTokens": 4096,
      "contextWindowTokens": 65536,
      "temperature": 0.2
    },
    "OpenRouterFast": {
      "provider": "openrouter",
      "model": "google/gemma-4-26b-a4b-it:free",
      "maxTokens": 4096,
      "contextWindowTokens": 65536,
      "temperature": 0.2
    },
    "GroqBackup": {
      "provider": "groq",
      "model": "llama-3.1-8b-instant",
      "maxTokens": 2048,
      "contextWindowTokens": 16384,
      "temperature": 0.2
    }
  },
  "agents": {
    "defaults": {
      "modelPreset": "OpenRouterPrimary",
      "fallbackModels": ["OpenRouterCoding", "OpenRouterFast", "GroqBackup"]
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
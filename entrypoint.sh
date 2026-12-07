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

# 2. Configure Groq (Primary) + OpenRouter (Fallback) + Telegram
cat <<EOF > /root/.nanobot/config.json
{
  "providers": {
    "groq": {
      "apiKey": "${GROQ_API_KEY}",
      "apiBase": "https://api.groq.com/openai/v1"
    },
    "openrouter": {
      "apiKey": "${OPENROUTER_API_KEY}"
    }
  },
  "modelPresets": {
    "GroqPrimary": {
      "provider": "groq",
      "model": "openai/gpt-oss-120b",
      "maxTokens": 4096,
      "contextWindowTokens": 65536,
      "temperature": 0.2
    },
    "GroqFastBackup": {
      "provider": "groq",
      "model": "openai/gpt-oss-20b",
      "maxTokens": 4096,
      "contextWindowTokens": 65536,
      "temperature": 0.2
    },
    "OpenRouterBackup": {
      "provider": "openrouter",
      "model": "openrouter/free",
      "maxTokens": 4096,
      "contextWindowTokens": 65536,
      "temperature": 0.2
    }
  },
  "agents": {
    "defaults": {
      "modelPreset": "GroqPrimary",
      "fallbackModels": ["GroqFastBackup", "OpenRouterBackup"]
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
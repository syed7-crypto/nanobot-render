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
import os, sys, json, time, math, threading, urllib.request, urllib.error
from datetime import datetime, timedelta, timezone
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

FREELMAPI_KEY = os.environ.get('FREELMAPI_API_KEY', '')
NVIDIA_KEY = os.environ.get('NVIDIA_API_KEY', '')
OPENROUTER_KEY = os.environ.get('OPENROUTER_API_KEY', '')
GROQ_KEY = os.environ.get('GROQ_API_KEY', '')
VAL_PROXY = os.environ.get('VAL_PROXY_URL', '').rstrip('/')
GEMINI_KEY = os.environ.get('GEMINI_API_KEY', '')
TG_TOKEN = os.environ.get('TELEGRAM_TOKEN', '')
ALERT_CHAT_ID = os.environ.get('TELEGRAM_ALERT_CHAT_ID', '-5487426240')

COOLDOWN_SEC = 300
ROUTE_CONFIG_COOLDOWN_SEC = 3600
TRANSIENT_HTTP_CODES = {408, 425, 429, 500, 502, 503, 504}
ROUTE_CONFIG_HTTP_CODES = {401, 403, 404, 410}
REQUEST_FATAL_HTTP_CODES = {413, 422}
MAX_REQUEST_CHARS = 90000
RETRY_DELAYS_SEC = (30, 60, 105, 150, 195, 240, 285, 330, 375, 420)
MAX_CHAIN_RETRIES = len(RETRY_DELAYS_SEC)
IST = timezone(timedelta(hours=5, minutes=30), name='IST')
STARTED_AT = time.time()
COOLDOWNS = {}      # {route_label: expire_timestamp}
last_alert = 0
STATS_LOCK = threading.Lock()
MODEL_STATS = {}
DAILY_DATE = datetime.now(IST).date()
DAILY_REQUESTS = 0
DAILY_TOKENS = 0
ROUTER_THREAD = None
USAGE_STATE_PATH = '/root/.nanobot/router_usage.json'

def notify_tg(text, urgent=False):
    global last_alert
    now = time.time()
    if not TG_TOKEN or ((now - last_alert) < 20 and not urgent):
        return False
    last_alert = now
    try:
        req = urllib.request.Request(
            f'https://api.telegram.org/bot{TG_TOKEN}/sendMessage',
            data=json.dumps({'chat_id': ALERT_CHAT_ID, 'text': text}).encode(),
            headers={'Content-Type': 'application/json'},
            method='POST'
        )
        urllib.request.urlopen(req, timeout=5).read()
        return True
    except (urllib.error.URLError, TimeoutError, OSError) as error:
        print(f'Could not send Telegram router alert: {error}', file=sys.stderr)
        return False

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

def send_json(handler, status, body):
    encoded = json.dumps(body).encode()
    handler.send_response(status)
    handler.send_header('Content-Type', 'application/json')
    handler.send_header('Cache-Control', 'no-store')
    handler.send_header('Content-Length', str(len(encoded)))
    handler.end_headers()
    handler.wfile.write(encoded)

def persist_usage_locked():
    state = {
        'date_ist': DAILY_DATE.isoformat(),
        'daily_requests': DAILY_REQUESTS,
        'daily_tokens': DAILY_TOKENS,
        'models': MODEL_STATS
    }
    temp_path = USAGE_STATE_PATH + '.tmp'
    try:
        os.makedirs(os.path.dirname(USAGE_STATE_PATH), exist_ok=True)
        with open(temp_path, 'w', encoding='utf-8') as state_file:
            json.dump(state, state_file)
        os.chmod(temp_path, 0o600)
        os.replace(temp_path, USAGE_STATE_PATH)
        return True
    except OSError as error:
        print(f'Could not persist router usage state: {error}', file=sys.stderr)
        return False

def load_usage_state():
    global DAILY_REQUESTS, DAILY_TOKENS, MODEL_STATS
    try:
        with open(USAGE_STATE_PATH, encoding='utf-8') as state_file:
            state = json.load(state_file)
    except FileNotFoundError:
        return
    except (OSError, ValueError) as error:
        print(f'Resetting unreadable router usage state: {error}', file=sys.stderr)
        return
    if not isinstance(state, dict):
        print('Resetting unreadable router usage state: expected an object', file=sys.stderr)
        return
    if state.get('date_ist') != DAILY_DATE.isoformat():
        return
    try:
        daily_requests = max(0, int(state.get('daily_requests', 0)))
        daily_tokens = max(0, int(state.get('daily_tokens', 0)))
        models = state.get('models', {})
        if not isinstance(models, dict):
            raise ValueError('model stats must be an object')
        validated_models = {}
        for label, entry in models.items():
            if not isinstance(label, str) or not isinstance(entry, dict):
                raise ValueError('invalid model stats entry')
            validated_models[label] = {
                'model': str(entry['model']),
                'requests': max(0, int(entry['requests'])),
                'successes': max(0, int(entry['successes'])),
                'errors': max(0, int(entry['errors'])),
                'latency_ms_total': max(0.0, float(entry['latency_ms_total'])),
                'tokens': max(0, int(entry['tokens']))
            }
    except (KeyError, TypeError, ValueError) as error:
        print(f'Resetting unreadable router usage state: {error}', file=sys.stderr)
        return
    DAILY_REQUESTS = daily_requests
    DAILY_TOKENS = daily_tokens
    MODEL_STATS = validated_models

def reset_daily_counters():
    global DAILY_DATE, DAILY_REQUESTS, DAILY_TOKENS
    today = datetime.now(IST).date()
    if DAILY_DATE != today:
        DAILY_DATE = today
        DAILY_REQUESTS = 0
        DAILY_TOKENS = 0
        MODEL_STATS.clear()
        persist_usage_locked()

def record_request():
    global DAILY_REQUESTS
    with STATS_LOCK:
        reset_daily_counters()
        DAILY_REQUESTS += 1
        persist_usage_locked()

def record_attempt_start(label, model_id):
    with STATS_LOCK:
        entry = MODEL_STATS.setdefault(label, {
            'model': model_id,
            'requests': 0,
            'successes': 0,
            'errors': 0,
            'latency_ms_total': 0.0,
            'tokens': 0
        })
        entry['requests'] += 1
        persist_usage_locked()
    return time.monotonic()

def record_attempt_finish(label, succeeded, started_at, tokens=0):
    global DAILY_TOKENS
    elapsed_ms = (time.monotonic() - started_at) * 1000
    with STATS_LOCK:
        entry = MODEL_STATS[label]
        entry['successes' if succeeded else 'errors'] += 1
        entry['latency_ms_total'] += elapsed_ms
        entry['tokens'] += tokens
        if succeeded:
            reset_daily_counters()
            DAILY_TOKENS += tokens
        persist_usage_locked()

def estimate_tokens(value):
    encoded = json.dumps(value, ensure_ascii=False).encode('utf-8')
    return max(1, math.ceil(len(encoded) / 4))

def response_tokens(data, request_body, assistant_message):
    usage = data.get('usage') or {}
    if not isinstance(usage, dict):
        usage = {}
    total = usage.get('total_tokens')
    if total is not None:
        try:
            return max(0, int(total))
        except (TypeError, ValueError):
            pass
    prompt = usage.get('prompt_tokens', usage.get('input_tokens'))
    completion = usage.get('completion_tokens', usage.get('output_tokens'))
    try:
        if prompt is not None or completion is not None:
            return max(0, int(prompt or 0) + int(completion or 0))
    except (TypeError, ValueError):
        pass
    return estimate_tokens(request_body) + estimate_tokens(assistant_message)

def get_stats():
    now = time.time()
    with STATS_LOCK:
        reset_daily_counters()
        models = {
            label: {
                **entry,
                'average_latency_ms': round(entry['latency_ms_total'] / entry['requests'], 1)
                    if entry['requests'] else 0
            }
            for label, entry in MODEL_STATS.items()
        }
        cooldowns = {
            label: max(0, math.ceil(expires - now))
            for label, expires in COOLDOWNS.items() if expires > now
        }
        return {
            'date_ist': DAILY_DATE.isoformat(),
            'daily_requests': DAILY_REQUESTS,
            'daily_tokens': DAILY_TOKENS,
            'models': models,
            'active_cooldowns_seconds': cooldowns
        }

def active_provider_count():
    now = time.time()
    with STATS_LOCK:
        return len({
            url.split('/')[2]
            for label, url, key, _model in ROUTES + VISION_ROUTES
            if key and url.startswith('http') and COOLDOWNS.get(label, 0) <= now
        })

def trim_old_turns(body):
    while len(json.dumps(body, ensure_ascii=False)) > MAX_REQUEST_CHARS:
        messages = body['messages']
        user_indexes = [i for i, message in enumerate(messages) if message.get('role') == 'user']
        if len(user_indexes) < 2:
            return False
        start, end = user_indexes[:2]
        body['messages'] = [
            message for i, message in enumerate(messages)
            if not (start <= i < end and message.get('role') not in ('system', 'developer'))
        ]
    return True

def is_stats_command(messages):
    latest_user = next((message for message in reversed(messages) if message.get('role') == 'user'), None)
    if not latest_user or not isinstance(latest_user.get('content'), str):
        return False
    return latest_user['content'].strip().casefold() in ('show router stats', '/routerstats')

def format_stats():
    stats = get_stats()
    lines = [
        f"Router stats ({stats['date_ist']} IST)",
        f"Requests: {stats['daily_requests']} today",
        f"Tokens used: {stats['daily_tokens']:,}"
    ]
    for label, model in stats['models'].items():
        lines.append(
            f"{label} [{model['model']}]: {model['requests']} requests, "
            f"{model['successes']} success, {model['errors']} errors, "
            f"{model['average_latency_ms']} ms avg, {model['tokens']:,} tokens"
        )
    if stats['active_cooldowns_seconds']:
        lines.append('Cooldowns: ' + ', '.join(
            f'{label} {seconds}s' for label, seconds in stats['active_cooldowns_seconds'].items()
        ))
    else:
        lines.append('Cooldowns: none')
    return '\n'.join(lines)

def make_completion(message, model):
    return {
        'id': 'chatcmpl-router-stats',
        'object': 'chat.completion',
        'created': int(time.time()),
        'model': model,
        'choices': [{
            'index': 0,
            'message': {'role': 'assistant', 'content': message},
            'finish_reason': 'stop'
        }]
    }

class SmartRouter(BaseHTTPRequestHandler):
    def send_completion(self, data, was_streaming, model_id):
        if not was_streaming:
            send_json(self, 200, data)
            return
        choice = (data.get('choices') or [{}])[0]
        msg = choice.get('message') or {}
        finish = choice.get('finish_reason') or ('tool_calls' if msg.get('tool_calls') else 'stop')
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
        self.send_header('Cache-Control', 'no-store')
        self.end_headers()
        self.wfile.write(sse)

    def do_GET(self):
        if self.path != '/stats':
            send_json(self, 404, {'error': 'Not found'})
            return
        send_json(self, 200, get_stats())

    def do_POST(self):
        try:
            length = int(self.headers.get('Content-Length', 0))
            raw_body = json.loads(self.rfile.read(length))
        except (ValueError, TypeError):
            send_json(self, 400, {'error': 'Invalid JSON request'})
            return
        if not isinstance(raw_body, dict) or not isinstance(raw_body.get('messages'), list):
            send_json(self, 400, {'error': 'Request must include a messages array'})
            return
        if not all(isinstance(message, dict) for message in raw_body['messages']):
            send_json(self, 400, {'error': 'Each message must be an object'})
            return
        for msg in raw_body['messages']:
            msg.pop('reasoning_content', None)
            msg.pop('reasoning', None)

        requested_model = raw_body.get('model', 'smart-auto')
        was_streaming = bool(raw_body.get('stream'))
        if is_stats_command(raw_body['messages']):
            self.send_completion(make_completion(format_stats(), requested_model), was_streaming, requested_model)
            return

        if not trim_old_turns(raw_body):
            send_json(self, 413, {'error': 'Request is too large after trimming older chat turns'})
            return
        record_request()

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
            with STATS_LOCK:
                active_routes = [r for r in pool if COOLDOWNS.get(r[0], 0) <= now] or pool

        last_err = b'{"error": "All providers failed"}'
        last_code = 502

        try:
            retry_number = 0
            while True:
                should_retry = False
                stop_retries = False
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

                    req_timeout = 125 if 'freellmapi-instance.onrender.com' in url else 25
                    req = urllib.request.Request(url, data=json.dumps(payload).encode(), headers=headers, method='POST')
                    attempt_started = record_attempt_start(label, model_id)
                    try:
                        with urllib.request.urlopen(req, timeout=req_timeout) as r:
                            resp = r.read()
                            data = json.loads(resp)
                            if not isinstance(data, dict):
                                raise ValueError('Provider returned an invalid response')
                            choices = data.get('choices')
                            if not isinstance(choices, list) or not choices or not isinstance(choices[0], dict):
                                raise ValueError('Provider returned an invalid response')
                            choice = choices[0]
                            msg = choice.get('message') or {}
                            if not isinstance(msg, dict) or not msg:
                                raise ValueError('Empty assistant message')
                            used_tokens = response_tokens(data, raw_body, msg)
                            record_attempt_finish(label, True, attempt_started, used_tokens)
                            self.send_completion(data, was_streaming, model_id)
                            return
                    except urllib.error.HTTPError as e:
                        record_attempt_finish(label, False, attempt_started)
                        last_code = e.code
                        last_err = e.read() or json.dumps({'error': f'Provider returned HTTP {e.code}'}).encode()
                        if e.code in TRANSIENT_HTTP_CODES:
                            cooldown = COOLDOWN_SEC
                            pause = 'paused 5m'
                            should_retry = True
                        elif e.code in ROUTE_CONFIG_HTTP_CODES:
                            cooldown = ROUTE_CONFIG_COOLDOWN_SEC
                            pause = 'paused 60m; check provider configuration'
                        elif e.code in REQUEST_FATAL_HTTP_CODES:
                            stop_retries = True
                            break
                        elif e.code == 400:
                            cooldown = 0
                            pause = 'not paused'
                        else:
                            stop_retries = True
                            break
                        if cooldown:
                            with STATS_LOCK:
                                COOLDOWNS[label] = time.time() + cooldown
                        next_name = active_routes[idx + 1][0] if idx + 1 < len(active_routes) else 'none'
                        notify_tg(f'⚡ {label} returned HTTP {e.code} ({pause}) → switching to {next_name}...')
                        continue
                    except (urllib.error.URLError, TimeoutError, OSError, ValueError) as e:
                        record_attempt_finish(label, False, attempt_started)
                        last_code = 502
                        last_err = json.dumps({'error': str(e)}).encode()
                        with STATS_LOCK:
                            COOLDOWNS[label] = time.time() + COOLDOWN_SEC
                        should_retry = True
                        next_name = active_routes[idx + 1][0] if idx + 1 < len(active_routes) else 'none'
                        notify_tg(f'⚡ {label} request/response failed (paused 5m) → switching to {next_name}...')
                        continue

                if should_retry and not stop_retries and retry_number < MAX_CHAIN_RETRIES:
                    retry_number += 1
                    wait_seconds = RETRY_DELAYS_SEC[retry_number - 1]
                    notify_tg(
                        f'⏳ All providers failed. Retrying the full provider chain '
                        f'({retry_number}/{MAX_CHAIN_RETRIES}) in {wait_seconds} seconds.',
                        urgent=True
                    )
                    time.sleep(wait_seconds)
                    continue

                if should_retry and not stop_retries:
                    message = (
                        f'All providers remained unavailable after {MAX_CHAIN_RETRIES} retries. '
                        'Reply "continue" to retry your request with this conversation context.'
                    )
                    notify_tg(
                        f'⚠️ Provider retries exhausted after {MAX_CHAIN_RETRIES} retries. '
                        'The continue prompt was returned to the originating conversation.',
                        urgent=True
                    )
                    self.send_completion(make_completion(message, requested_model), was_streaming, requested_model)
                    return

                self.send_response(last_code)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Cache-Control', 'no-store')
                self.end_headers()
                self.wfile.write(last_err)
                return
        except (BrokenPipeError, ConnectionResetError):
            return

    def log_message(self, *a):
        pass

class HealthHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path not in ('/', '/health'):
            send_json(self, 404, {'error': 'Not found'})
            return
        router_up = ROUTER_THREAD is not None and ROUTER_THREAD.is_alive()
        send_json(self, 200 if router_up else 503, {
            'status': 'ok' if router_up else 'unavailable',
            'uptime_seconds': max(0, int(time.time() - STARTED_AT)),
            'router_status': 'up' if router_up else 'down',
            'active_provider_count': active_provider_count()
        })

    def log_message(self, *a):
        pass

if __name__ == '__main__':
    load_usage_state()
    router_server = ThreadingHTTPServer(('127.0.0.1', 11435), SmartRouter)
    ROUTER_THREAD = threading.Thread(target=router_server.serve_forever, daemon=True)
    ROUTER_THREAD.start()
    health_server = ThreadingHTTPServer(('0.0.0.0', int(os.environ.get('PORT', '10000'))), HealthHandler)
    health_server.serve_forever()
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
      "contextWindowTokens": 24000,
      "temperature": 0.2
    },
    "freellmapi": {
      "provider": "custom",
      "model": "auto",
      "contextWindowTokens": 24000,
      "temperature": 0.2
    },
    "gemini-3.8": {
      "provider": "custom",
      "model": "gemini-3.8-flash",
      "contextWindowTokens": 24000,
      "temperature": 0.2
    },
    "nemotron-550b": {
      "provider": "custom",
      "model": "nvidia/nemotron-3-ultra-550b-a55b",
      "contextWindowTokens": 24000,
      "temperature": 0.2
    },
    "mistral-large": {
      "provider": "custom",
      "model": "mistralai/mistral-large-4-1t-a52b",
      "contextWindowTokens": 24000,
      "temperature": 0.2
    },
    "groq-qwen": {
      "provider": "custom",
      "model": "qwen/qwen3.8-27b",
      "contextWindowTokens": 24000,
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
      "sendProgress": true
    },
    "websocket": {
      "enabled": false
    }
  }
}
EOF

python3 /tmp/router.py &

# 3. Public /health endpoint is served by the router process on $PORT

# 4. Write secrets to /root/.nanobot/.env (outside git workspace) so subshells & cron scripts can read them
cat <<EOF > /root/.nanobot/.env
GH_READ_TOKEN=${GH_READ_TOKEN}
TELEGRAM_TOKEN=${TELEGRAM_TOKEN}
GITHUB_GROUP_ID=-5188270404
GMAIL_GROUP_ID=-5518998671
GMAIL_USER=${GMAIL_USER}
GMAIL_APP_PASSWORD=${GMAIL_APP_PASSWORD}
TAVILY_API_KEY=${TAVILY_API_KEY}
CF_ACCOUNT_ID=${CF_ACCOUNT_ID}
CF_BROWSER_TOKEN=${CF_BROWSER_TOKEN}
EOF
chmod 600 /root/.nanobot/.env

notify_updates() {
  if [ -n "$3" ] && [ "$3" != "NO_NEW_UPDATES" ]; then
    nanobot agent -m "Summarize these new $1 in 3 concise bullets:
$3" --channel telegram --to "$2" || echo "$1 notification failed" >&2
  fi
}

# Prevent the old GitHub polling cron from replaying out of the action log.
ACTION_LOG=/root/.nanobot/workspace/cron/action.jsonl
if [ -f "$ACTION_LOG" ] && grep -q '1ad17362' "$ACTION_LOG"; then
  printf '%s\n' '{"action":"del","params":{"job_id":"1ad17362"}}' >> "$ACTION_LOG"
fi

# 5. Poll GitHub and Gmail before waking the agent (30 minutes, 08:00-23:59 IST).
(
  while true; do
    sleep 1800
    HOUR_IST=$(TZ="Asia/Kolkata" date +%H)
    if [ "$HOUR_IST" -ge 8 ] && [ "$HOUR_IST" -le 23 ]; then
      if GH_OUT=$(python3 /root/.nanobot/workspace/skills/github-assistant/gh_tool.py status --new-only); then
        notify_updates GitHub "-5188270404" "$GH_OUT"
      else
        echo "GitHub preflight failed" >&2
      fi

      if MAIL_OUT=$(python3 /root/.nanobot/workspace/skills/gmail-reader/gmail_tool.py unread --new-only); then
        notify_updates emails "-5518998671" "$MAIL_OUT"
      else
        echo "Gmail preflight failed" >&2
      fi
    fi
  done
) &

# 6. Enable Telegram plugin and start headless gateway
nanobot plugins enable telegram || true
exec nanobot gateway
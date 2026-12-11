FROM python:3.12-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    git curl ca-certificates && \
    rm -rf /var/lib/apt/lists/*

WORKDIR /app

RUN pip install --no-cache-dir nanobot-ai

COPY entrypoint.sh /app/entrypoint.sh
COPY preflight_poller.py /app/preflight_poller.py
RUN chmod +x /app/entrypoint.sh

CMD ["/app/entrypoint.sh"]
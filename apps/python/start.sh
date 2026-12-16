#!/bin/sh
# How app.service starts your app: systemd runs this file as python, from /home/python/app, with
# PORT=8000. It is yours: rc update never changes it. After a change, run: systemctl restart app
#
# Your app must listen on PORT (8000) on all interfaces (0.0.0.0), not only on 127.0.0.1: the HTTPS
# proxy reaches it from its container. The proxy sends the visitor's scheme (https) and IP address in
# X-Forwarded-Proto and X-Forwarded-For, and --forwarded-allow-ips '*' lets the server trust them:
# only the proxy reaches port 8000, and it replaces those headers when a visitor sends them.
# Your own environment variables go here, for example:
#   export DATABASE_URL=postgresql://...
# (or in your app's own .env, read by your app).
#
# Django or Flask with gunicorn, in place of the last line. gunicorn must be one of your repository's
# own dependencies (uv add gunicorn in your repository, committed with its uv.lock, or a line in its
# requirements.txt), never a uv add on the server: the next deploy would drop it.
#   exec /home/python/app/.venv/bin/gunicorn myproject.wsgi --bind "0.0.0.0:${PORT:-8000}" --workers 2 --forwarded-allow-ips '*' --forwarder-headers ''
# (for Flask: app:app in place of myproject.wsgi)
exec /home/python/app/.venv/bin/uvicorn main:app --host 0.0.0.0 --port "${PORT:-8000}" --forwarded-allow-ips '*'

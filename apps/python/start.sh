#!/bin/sh
# How app.service starts your app: systemd runs this file as python, from /home/python/app, with
# PORT=8000. It is yours: rc update never changes it. After a change, run: systemctl restart app
#
# Your app must listen on PORT (8000) on all interfaces (0.0.0.0), not only on 127.0.0.1: the HTTPS
# proxy reaches it from its container. Your own environment variables go here, for example:
#   export DATABASE_URL=postgresql://...
# (or in your app's own .env, read by your app).
#
# Django or Flask with gunicorn (add it first: cd ~/app && uv add gunicorn), in place of the last line:
#   exec /home/python/app/.venv/bin/gunicorn myproject.wsgi --bind "0.0.0.0:${PORT:-8000}" --workers 2
# (for Flask: app:app in place of myproject.wsgi)
exec /home/python/app/.venv/bin/uvicorn main:app --host 0.0.0.0 --port "${PORT:-8000}"

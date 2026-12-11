"""metabase-init (one-shot, every `make up`): makes Metabase match this repo. Idempotent; safe to re-run.

Compose edition of platform-infra .charts/metabase/files/metabase_init.py, without LDAP (people log in with
Metabase accounts the admin creates).
1. First start only: Metabase's setup with the admin from .env (METABASE_ADMIN_EMAIL / METABASE_ADMIN_PASSWORD).
2. One Metabase database per StarRocks database people may query (env DATABASES), all with the StarRocks account
   `metabase` (role reporter: reads warehouse.rpt and warehouse.cube). The password is re-applied on every run,
   so a rotated .env value reaches Metabase at the next `make up`.

Prints no secrets.
"""

import json
import os
import time
import urllib.error
import urllib.request

URL = os.environ["MB_URL"].rstrip("/")
DATABASES = json.loads(os.environ["DATABASES"])  # Metabase database name -> StarRocks catalog.database


def log(*args):
    print("metabase-init:", *args, flush=True)


def call(method, path, body=None, session=None):
    data = None if body is None else json.dumps(body).encode()
    req = urllib.request.Request(URL + path, data=data, method=method, headers={"Content-Type": "application/json"})
    if session:
        req.add_header("X-Metabase-Session", session)
    try:
        with urllib.request.urlopen(req, timeout=120) as resp:
            raw = resp.read()
            return json.loads(raw) if raw else None
    except urllib.error.HTTPError as e:
        raise SystemExit(f"{method} {path} -> HTTP {e.code}: {e.read().decode(errors='replace')[:300]}") from None


def wait_healthy(tries=90):
    for i in range(tries):
        try:
            if call("GET", "/api/health").get("status") == "ok":
                return
        except (SystemExit, OSError) as e:  # starting, migrations running
            log(f"waiting for Metabase ({i + 1}/{tries}):", str(e)[:100])
        time.sleep(10)
    raise SystemExit("Metabase not healthy")


def retry(fn, what, tries=5):
    """A connection test can fail while Metabase is still syncing another database."""
    for i in range(tries):
        try:
            return fn()
        except SystemExit as e:
            if i == tries - 1:
                raise
            log(f"{what}: {str(e)[:120]} (retry {i + 1}/{tries - 1} in 20 s)")
            time.sleep(20)


wait_healthy()
email, password = os.environ["MB_ADMIN_EMAIL"], os.environ["MB_ADMIN_PASSWORD"]

# 1. setup (first start)
props = call("GET", "/api/session/properties")
if not props.get("has-user-setup"):
    call(
        "POST",
        "/api/setup",
        {
            "token": props["setup-token"],
            "user": {
                "email": email,
                "password": password,
                "first_name": "Platform",
                "last_name": "Admin",
                "site_name": os.environ["SITE_NAME"],
            },
            "prefs": {"site_name": os.environ["SITE_NAME"], "site_locale": "en", "allow_tracking": False},
        },
    )
    log(f"setup done (admin {email})")
else:
    log("setup: already done")
session = call("POST", "/api/session", {"username": email, "password": password})["id"]

# 2. StarRocks connections (Metabase's MySQL driver; StarRocks speaks the MySQL protocol)
dbs = call("GET", "/api/database", session=session)
dbs = {d["name"]: d for d in (dbs.get("data", []) if isinstance(dbs, dict) else dbs)}
if "Sample Database" in dbs:  # Metabase's demo database
    call("DELETE", f"/api/database/{dbs['Sample Database']['id']}", session=session)
    log("database Sample Database (Metabase demo): removed")
for name, dbname in DATABASES.items():
    details = {
        "host": os.environ["STARROCKS_HOST"],
        "port": 9030,
        "dbname": dbname,
        "user": os.environ["STARROCKS_USER"],
        "password": os.environ["STARROCKS_PASSWORD"],
        "ssl": False,
        "tunnel-enabled": False,
    }
    if name in dbs:
        db_id = dbs[name]["id"]
        retry(lambda i=db_id, d=details: call("PUT", f"/api/database/{i}", {"details": d}, session=session), name)
        log(f"database {name} ({dbname}): updated")
    else:
        body = {"engine": "mysql", "name": name, "details": details, "is_full_sync": True}
        retry(lambda b=body: call("POST", "/api/database", b, session=session), name)
        log(f"database {name} ({dbname}): created")
log("done")

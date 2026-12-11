"""polaris-init (one-shot, every `make up`): catalog, namespaces, roles and the StarRocks principal in realm POLARIS.

Compose edition of platform-infra manifests/polaris/polaris-bootstrap.py. Python stdlib only, idempotent, never
prints secrets.
- Catalog `warehouse` (INTERNAL, S3 on Silo, path-style, no STS) with namespaces stg/marts/cube/rpt.
- Catalog role warehouse_rw -> principal role engine_rw -> principal `starrocks`.
- The principal's client id/secret come from .env (POLARIS_STARROCKS_CLIENT_ID/SECRET): when a token cannot be
  obtained with them, the principal's credentials are reset to those values. .env is the only source of truth.
"""

import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

BASE = os.environ["POLARIS_URL"].rstrip("/")
REALM = "POLARIS"
CATALOG = "warehouse"
NAMESPACES = ["stg", "marts", "cube", "rpt"]
S3_ENDPOINT = "http://silo:9000"
# VIEW_FULL_METADATA: engines (dbt via StarRocks) list views when they list a namespace.
CATALOG_ROLES = {
    "warehouse_rw": [
        "TABLE_FULL_METADATA",
        "TABLE_READ_DATA",
        "TABLE_WRITE_DATA",
        "NAMESPACE_FULL_METADATA",
        "VIEW_FULL_METADATA",
    ],
}
PRINCIPAL_ROLES = {"engine_rw": "warehouse_rw"}
PRINCIPAL, PRINCIPAL_ROLE = "starrocks", "engine_rw"


def log(msg):
    print(f"polaris-init: {msg}", flush=True)


def call(method, url, body=None, token=None, form=None):
    h = {"Polaris-Realm": REALM}
    data = None
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
        h["Content-Type"] = "application/x-www-form-urlencoded"
    elif body is not None:
        data = json.dumps(body).encode()
        h["Content-Type"] = "application/json"
    if token:
        h["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, data=data, method=method, headers=h)
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        raw = e.read()
        try:
            return e.code, (json.loads(raw) if raw else None)
        except ValueError:
            return e.code, raw.decode(errors="replace")[:300]


def must(status, payload, what, allowed=(200, 201, 204)):
    if status not in allowed:
        log(f"FAILED {what}: HTTP {status} {payload}")
        sys.exit(1)


def token(client_id, client_secret):
    form = {
        "grant_type": "client_credentials",
        "client_id": client_id,
        "client_secret": client_secret,
        "scope": "PRINCIPAL_ROLE:ALL",
    }
    st, p = call("POST", f"{BASE}/api/catalog/v1/oauth/tokens", form=form)
    return p["access_token"] if st == 200 and p and p.get("access_token") else None


def root_token():
    for _ in range(90):
        try:
            t = token(os.environ["POLARIS_ROOT_CLIENT_ID"], os.environ["POLARIS_ROOT_CLIENT_SECRET"])
            if t:
                return t
            log("token endpoint not ready, retrying")
        except OSError as e:
            log(f"Polaris not reachable yet ({type(e).__name__}), retrying")
        time.sleep(5)
    log("gave up waiting for Polaris")
    sys.exit(1)


def main():
    t = root_token()
    mgmt = f"{BASE}/api/management/v1"
    log("authenticated as root")

    st, _ = call("GET", f"{mgmt}/catalogs/{CATALOG}", token=t)
    if st == 404:
        body = {
            "catalog": {
                "name": CATALOG,
                "type": "INTERNAL",
                "properties": {"default-base-location": "s3://warehouse/"},
                "storageConfigInfo": {
                    "storageType": "S3",
                    "allowedLocations": ["s3://warehouse/"],
                    "endpoint": S3_ENDPOINT,
                    "endpointInternal": S3_ENDPOINT,
                    "pathStyleAccess": True,
                    "stsUnavailable": True,
                    "region": "us-east-1",
                },
            }
        }
        must(*call("POST", f"{mgmt}/catalogs", body=body, token=t), "create catalog")
        log(f"created catalog {CATALOG}")
    else:
        must(st, None, "get catalog", (200,))
        log(f"keep catalog {CATALOG}")

    for ns in NAMESPACES:
        st, _ = call("GET", f"{BASE}/api/catalog/v1/{CATALOG}/namespaces/{ns}", token=t)
        if st == 404:
            must(
                *call("POST", f"{BASE}/api/catalog/v1/{CATALOG}/namespaces", body={"namespace": [ns]}, token=t),
                f"create namespace {ns}",
            )
            log(f"created namespace {ns}")
        else:
            must(st, None, f"get namespace {ns}", (200,))
    log(f"namespaces: {', '.join(NAMESPACES)}")

    for role, privs in CATALOG_ROLES.items():
        st, p = call("POST", f"{mgmt}/catalogs/{CATALOG}/catalog-roles", body={"catalogRole": {"name": role}}, token=t)
        must(st, p, f"create catalog role {role}", (200, 201, 409))
        for priv in privs:  # PUT grant is idempotent
            must(
                *call(
                    "PUT",
                    f"{mgmt}/catalogs/{CATALOG}/catalog-roles/{role}/grants",
                    body={"grant": {"type": "catalog", "privilege": priv}},
                    token=t,
                ),
                f"grant {priv} to {role}",
            )
        log(f"catalog role {role}: {', '.join(privs)}")

    for prole, crole in PRINCIPAL_ROLES.items():
        st, p = call("POST", f"{mgmt}/principal-roles", body={"principalRole": {"name": prole}}, token=t)
        must(st, p, f"create principal role {prole}", (200, 201, 409))
        must(
            *call(
                "PUT",
                f"{mgmt}/principal-roles/{prole}/catalog-roles/{CATALOG}",
                body={"catalogRole": {"name": crole}},
                token=t,
            ),
            f"assign {crole} to {prole}",
        )
        log(f"principal role {prole} -> catalog role {crole}")

    cid, secret = os.environ["POLARIS_STARROCKS_CLIENT_ID"], os.environ["POLARIS_STARROCKS_CLIENT_SECRET"]
    st, p = call(
        "POST",
        f"{mgmt}/principals",
        body={"principal": {"name": PRINCIPAL}, "credentialRotationRequired": False},
        token=t,
    )
    must(st, p, f"create principal {PRINCIPAL}", (200, 201, 409))
    log(f"{'created' if st in (200, 201) else 'keep'} principal {PRINCIPAL}")
    if token(cid, secret):
        log(f"principal {PRINCIPAL}: credentials match .env")
    else:
        st, p = call(
            "POST", f"{mgmt}/principals/{PRINCIPAL}/reset", body={"clientId": cid, "clientSecret": secret}, token=t
        )
        must(st, "(response hidden)", f"reset credentials of {PRINCIPAL}", (200,))
        log(f"principal {PRINCIPAL}: credentials set from .env")
    must(
        *call(
            "PUT",
            f"{mgmt}/principals/{PRINCIPAL}/principal-roles",
            body={"principalRole": {"name": PRINCIPAL_ROLE}},
            token=t,
        ),
        f"assign {PRINCIPAL_ROLE}",
    )
    log(f"principal {PRINCIPAL} -> principal role {PRINCIPAL_ROLE}")
    log("done")


if __name__ == "__main__":
    main()

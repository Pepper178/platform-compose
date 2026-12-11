#!/usr/bin/env bash
# polaris-admin-bootstrap (one-shot, before Polaris starts): bootstrap realm POLARIS (schema + root principal) with
# the Polaris admin tool. Skips cleanly when the realm is already bootstrapped. Root credentials go via a file,
# never argv, and the file is removed afterwards.
set -euo pipefail
umask 077
# YAML credentials file keyed by realm (the admin tool does not allow -r together with -f).
printf 'POLARIS:\n  client-id: "%s"\n  client-secret: "%s"\n' "$POLARIS_ROOT_CLIENT_ID" "$POLARIS_ROOT_CLIENT_SECRET" \
  > /tmp/root-credentials.yaml
unset POLARIS_ROOT_CLIENT_SECRET
set +e
/opt/jboss/container/java/run/run-java.sh bootstrap -f /tmp/root-credentials.yaml > /tmp/out 2>&1
rc=$?
set -e
rm -f /tmp/root-credentials.yaml
grep -vE 'client_secret|clientSecret' /tmp/out | grep -vE '^INFO (exec|running)' || true
if grep -qiE 'already (been )?bootstrapped' /tmp/out; then
  echo "polaris-admin-bootstrap: realm POLARIS already bootstrapped, skipping"; exit 0
fi
if [ $rc -eq 0 ]; then echo "polaris-admin-bootstrap: realm POLARIS bootstrapped"; exit 0; fi
echo "polaris-admin-bootstrap: FAILED (exit $rc)"; exit $rc

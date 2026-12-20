#!/usr/bin/env bash
# Create (or reset) the "health-check" service account used by owui-autoupdate.sh,
# and store its password in HC_CRED_FILE (chmod 600).
#
# Since Open WebUI 0.14.2 an API token must map to a real login session, so the
# auto-update probe signs in as a dedicated admin account instead of minting a
# bare token. Run this once, after Open WebUI is up, and again only if you lose
# the cred file.
#
#   scripts/owui-create-healthcheck.sh ~/.config/owui-autoupdate/local.conf
set -euo pipefail
CONF="${1:?usage: owui-create-healthcheck.sh <config-file>}"
# shellcheck disable=SC1090
. "$CONF"
: "${CTR:=open-webui}"
: "${DOCKER:=docker}"
: "${STATE_DIR:=$HOME/.local/state/owui-autoupdate}"
: "${HC_EMAIL:=healthcheck@local}"
: "${HC_CRED_FILE:=$STATE_DIR/healthcheck.cred}"

mkdir -p "$STATE_DIR" "$(dirname "$HC_CRED_FILE")"
PW="$(openssl rand -hex 16)"

# Create/reset the account from INSIDE the container, through Open WebUI's own
# ORM, so the password hashing matches the app exactly. The password is passed
# through the environment, never on the command line.
"$DOCKER" exec -e HC_EMAIL="$HC_EMAIL" -e HC_PW="$PW" -i "$CTR" python3 - <<'PY'
import os, sys, asyncio
sys.path.insert(0, "/app/backend")
# 0.14.x refuses to import without the secret key; read it from the data dir.
if "WEBUI_SECRET_KEY" not in os.environ:
    for p in ("/app/backend/data/.webui_secret_key", "/app/backend/.webui_secret_key"):
        if os.path.exists(p):
            os.environ["WEBUI_SECRET_KEY"] = open(p).read().strip()
            break
from open_webui.models.auths import Auths
from open_webui.models.users import Users
from open_webui.utils.auth import get_password_hash

email, pw = os.environ["HC_EMAIL"], os.environ["HC_PW"]

async def resolve(v):
    return await v if asyncio.iscoroutine(v) else v

async def main():
    h = await resolve(get_password_hash(pw))
    u = await resolve(Users.get_user_by_email(email))
    if u:
        await resolve(Auths.update_user_password_by_id(u.id, h))
        print("reset existing account:", email)
    else:
        await resolve(Auths.insert_new_auth(email=email, password=h, name="Healthcheck", role="admin"))
        print("created admin account:", email)

asyncio.run(main())
PY

umask 077
printf '%s' "$PW" > "$HC_CRED_FILE"
chmod 600 "$HC_CRED_FILE"
echo "Password stored in $HC_CRED_FILE (chmod 600)."

#!/bin/bash
# /open-terminal/git-push-with-token.sh
#
# Pushes a branch to GitHub using a GitHub App installation token, then
# shows the commit the remote branch now points at.
#
# Run from inside the repository.
#
# Usage: git-push-with-token.sh [branch] [repo]
#   branch  defaults to the current branch
#   repo    defaults to the 'origin' remote, as host/owner/name
#           (e.g. github.com/thetomcraig/HERON)
#
# Requires: git 2.31+, python3 with PyJWT

set -euo pipefail

# Configuration (override with environment variables if needed)
APP_ID="${GITHUB_APP_ID:-5895344}"
# Installation ID is looked up per repo; set GITHUB_INSTALLATION_ID to force one.
INSTALLATION_ID="${GITHUB_INSTALLATION_ID:-}"
# Inside the AESOP container, secrets are mounted at /run/secrets/
PRIVATE_KEY_PATH="${GITHUB_APP_KEY_PATH:-/run/secrets/github_app_private_key}"

fail() { echo "ERROR: $*" >&2; exit 1; }

echo "git-push-with-token v4 (auto-detects branch, repo and installation)"

# --- Checks -----------------------------------------------------------------

git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || fail "Not inside a git repository. cd into the repository first."

[ -f "$PRIVATE_KEY_PATH" ] \
    || fail "GitHub App private key not found at $PRIVATE_KEY_PATH"

# --- Work out branch and repo ----------------------------------------------

BRANCH="${1:-$(git branch --show-current)}"
[ -n "$BRANCH" ] || fail "Detached HEAD. Pass the branch name as the first argument."

git show-ref --verify --quiet "refs/heads/$BRANCH" \
    || fail "Local branch '$BRANCH' does not exist."

if [ -n "${2:-}" ]; then
    REPO="$2"
else
    ORIGIN_URL=$(git remote get-url origin 2>/dev/null) \
        || fail "No 'origin' remote configured."
    # Normalise any URL style to host/owner/name:
    #   https://github.com/o/r.git, https://user@github.com/o/r,
    #   git@github.com:o/r.git, ssh://git@github.com/o/r.git
    REPO=$(printf '%s' "$ORIGIN_URL" | sed -E \
        -e 's|^https?://([^@/]+@)?||' \
        -e 's|^ssh://([^@/]+@)?||' \
        -e 's|^[^@/]+@([^:]+):|\1/|' \
        -e 's|\.git$||' \
        -e 's|/$||')
fi

HOST="${REPO%%/*}"
URL="https://${REPO}.git"

echo "Pushing branch '${BRANCH}' to ${REPO}"

# --- Get an installation token (never printed) ------------------------------

TOKEN=$(APP_ID="$APP_ID" INSTALLATION_ID="$INSTALLATION_ID" \
        REPO_PATH="${REPO#*/}" PRIVATE_KEY_PATH="$PRIVATE_KEY_PATH" python3 - <<'PY'
import json, os, pathlib, sys, time, urllib.error, urllib.request

try:
    import jwt
except ImportError:
    sys.exit("PyJWT is not installed (pip install pyjwt cryptography)")

import base64, hashlib
from cryptography.hazmat.primitives import serialization

key_path = os.environ["PRIVATE_KEY_PATH"]
private_key = pathlib.Path(key_path).read_text()
app_id = os.environ["APP_ID"].strip()

# Fingerprint of the key's public half, in the same SHA256 form GitHub shows
# under the app's "Private keys" section. Safe to print; it is not the key.
try:
    pub = serialization.load_pem_private_key(
        private_key.encode(), password=None).public_key()
    der = pub.public_bytes(serialization.Encoding.DER,
                           serialization.PublicFormat.SubjectPublicKeyInfo)
    fingerprint = "SHA256:" + base64.b64encode(
        hashlib.sha256(der).digest()).decode()
except Exception as e:
    sys.exit(f"Private key at {key_path} could not be read as a PEM RSA key: {e}")

now = int(time.time())
app_jwt = jwt.encode(
    {"iat": now - 60, "exp": now + 9 * 60, "iss": app_id},
    private_key,
    algorithm="RS256",
)
if isinstance(app_jwt, bytes):          # PyJWT < 2.0 returns bytes
    app_jwt = app_jwt.decode()

def diagnostics():
    return (f"  app id:          {app_id}\n"
            f"  key file:        {key_path}\n"
            f"  key fingerprint: {fingerprint}\n"
            f"  repo:            {os.environ['REPO_PATH']}\n"
            f"  installation:    {os.environ.get('INSTALLATION_ID') or '(look up)'}\n"
            f"  local UTC time:  {time.strftime('%Y-%m-%d %H:%M:%S', time.gmtime())}\n"
            f"  PyJWT version:   {jwt.__version__}")

class APIError(Exception):
    pass

def call(step, url, method="GET"):
    req = urllib.request.Request(url, method=method, headers={
        "Authorization": f"Bearer {app_jwt}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
    })
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.load(resp)
    except urllib.error.HTTPError as e:
        body = e.read().decode(errors="replace")
        if e.code == 404 and step == "lookup":
            raise
        raise APIError(f"GitHub API error during {step} "
                       f"({method} {url}): HTTP {e.code}: {body}") from None

repo_path = os.environ["REPO_PATH"]          # owner/name
installation_id = os.environ.get("INSTALLATION_ID", "")

try:
    if not installation_id:
        # Find the installation that covers this repo (repos under
        # different owners belong to different installations).
        try:
            installation_id = call("lookup",
                f"https://api.github.com/repos/{repo_path}/installation")["id"]
        except urllib.error.HTTPError as e:
            if e.code == 404:
                sys.exit(f"The GitHub App is not installed on {repo_path}, "
                         "or that repo is not in its selected repositories.")
            raise
        print(f"Using installation {installation_id} for {repo_path}",
              file=sys.stderr)

    tok = call("token request",
               f"https://api.github.com/app/installations/{installation_id}"
               f"/access_tokens", method="POST")
    perms = tok.get("permissions", {})
    if perms.get("contents") != "write":
        print(f"WARNING: token has contents={perms.get('contents')!r}, "
              "pushing needs 'write'", file=sys.stderr)
    print(tok["token"])
except APIError as e:
    sys.exit(f"{e}\n{diagnostics()}")
except (urllib.error.URLError, KeyError, ValueError) as e:
    sys.exit(f"Could not get installation token: {e}\n{diagnostics()}")
PY
) || fail "Token generation failed (see message above)."

# --- Authenticate git via a header, so the token never appears in URLs,
#     error messages, or the process list ------------------------------------

AUTH=$(printf 'x-access-token:%s' "$TOKEN" | base64 | tr -d '\n')
unset TOKEN

export GIT_CONFIG_COUNT=1
export GIT_CONFIG_KEY_0="http.https://${HOST}/.extraheader"
export GIT_CONFIG_VALUE_0="AUTHORIZATION: basic ${AUTH}"
export GIT_TERMINAL_PROMPT=0
export PUSH_VIA_SCRIPT=1   # lets an optional pre-push hook allow this push

# --- Push -------------------------------------------------------------------

git push "$URL" "refs/heads/${BRANCH}:refs/heads/${BRANCH}" \
    || fail "git push failed (see message above)."

# --- Verify: update origin/<branch> and show where it now points ------------

git fetch --quiet "$URL" "+refs/heads/${BRANCH}:refs/remotes/origin/${BRANCH}" \
    || fail "Push succeeded, but fetching the remote branch to verify failed."

echo "Remote '${BRANCH}' is now at:"
git log -1 --oneline "origin/${BRANCH}"

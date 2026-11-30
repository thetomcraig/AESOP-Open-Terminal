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
INSTALLATION_ID="${GITHUB_INSTALLATION_ID:-185182264}"
# Inside the AESOP container, secrets are mounted at /run/secrets/
PRIVATE_KEY_PATH="${GITHUB_APP_KEY_PATH:-/run/secrets/github_app_private_key}"

fail() { echo "ERROR: $*" >&2; exit 1; }

echo "git-push-with-token v2 (auto-detects branch and repo)"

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
        PRIVATE_KEY_PATH="$PRIVATE_KEY_PATH" python3 - <<'PY'
import json, os, pathlib, sys, time, urllib.error, urllib.request

try:
    import jwt
except ImportError:
    sys.exit("PyJWT is not installed (pip install pyjwt cryptography)")

private_key = pathlib.Path(os.environ["PRIVATE_KEY_PATH"]).read_text()
now = int(time.time())
app_jwt = jwt.encode(
    {"iat": now - 60, "exp": now + 9 * 60, "iss": os.environ["APP_ID"]},
    private_key,
    algorithm="RS256",
)

req = urllib.request.Request(
    f"https://api.github.com/app/installations/{os.environ['INSTALLATION_ID']}/access_tokens",
    method="POST",
    headers={
        "Authorization": f"Bearer {app_jwt}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
    },
)

try:
    with urllib.request.urlopen(req, timeout=30) as resp:
        print(json.load(resp)["token"])
except urllib.error.HTTPError as e:
    sys.exit(f"GitHub API error {e.code}: {e.read().decode(errors='replace')}")
except (urllib.error.URLError, KeyError, ValueError) as e:
    sys.exit(f"Could not get installation token: {e}")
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

#!/usr/bin/env bash
set -euo pipefail

# Requirements:
# - Env: GITLAB_TOKEN (or GITLAB_PRIVATE_TOKEN or GL_TOKEN) OR GITLAB_OAUTH_TOKEN
# - Runs inside a git repo with a configured remote
# - Must be on a branch (not detached HEAD)
# - Current branch must have an open merge request
#
# Optional env:
# - GITLAB_BASE_URL (e.g. https://gitlab.mycompany.com). If unset, derived from remote host.
#
# Usage:
#   draft [-U|--undraft] [--draft=true|false]
#
# Behavior:
# - Finds the most recent open MR for the current branch
# - By default, adds "Draft: " prefix to MR title if not already present
# - With -U/--undraft, removes Draft/WIP prefix from title
# - With --draft=true|false, explicitly sets draft state
# - Exits early if MR already has the desired draft state
# - Updates MR title via GitLab REST API

source ~/.bash/utils/gitlab/env.sh

# Initialize draft state (default: true, meaning add Draft: prefix)
draft_value="true"

# Parse command-line options
while [ $# -gt 0 ]; do
  case "$1" in
    -U|--undraft)
      draft_value="false"
      ;;
    --draft=*)
      # Parse --draft=true or --draft=false
      v="${1#*=}"
      case "$v" in
        true|false) draft_value="$v" ;;
        *) echo "Invalid --draft value: $v (use true|false)" >&2; exit 2 ;;
      esac
      ;;
    --draft)
      # Parse --draft true or --draft false (space-separated)
      shift || { echo "Missing value for --draft" >&2; exit 2; }
      case "$1" in
        true|false) draft_value="$1" ;;
        *) echo "Invalid --draft value: $1 (use true|false)" >&2; exit 2 ;;
      esac
      ;;
    --) shift; break ;;
    -*) echo "Unknown option: $1" >&2; exit 2 ;;
    *) break ;;
  esac
  shift
done

# Validate we're in a git repository
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || { echo "Error: not inside a git repository." >&2; exit 1; }

# Build GitLab API authentication header
# Supports multiple token env vars (private token or OAuth bearer token)
auth_header=""
if [ -n "${GITLAB_TOKEN:-}" ]; then
  auth_header="PRIVATE-TOKEN: ${GITLAB_TOKEN}"
elif [ -n "${GITLAB_PRIVATE_TOKEN:-}" ]; then
  auth_header="PRIVATE-TOKEN: ${GITLAB_PRIVATE_TOKEN}"
elif [ -n "${GL_TOKEN:-}" ]; then
  auth_header="PRIVATE-TOKEN: ${GL_TOKEN}"
elif [ -n "${GITLAB_OAUTH_TOKEN:-}" ]; then
  auth_header="Authorization: Bearer ${GITLAB_OAUTH_TOKEN}"
else
  echo "Error: set GITLAB_TOKEN (or GITLAB_OAUTH_TOKEN) for API auth." >&2
  exit 1
fi

# Get current branch name (used to find the MR)
branch="$(git symbolic-ref --quiet --short HEAD || true)"
[ -n "$branch" ] || { echo "Error: detached HEAD; checkout a branch." >&2; exit 1; }

# Find remote (prefer 'origin', fall back to first available remote)
remote_name="origin"
if ! git remote get-url "$remote_name" >/dev/null 2>&1; then
  remote_name="$(git remote | head -n1 || true)"
  [ -z "$remote_name" ] && { echo "Error: no git remotes found." >&2; exit 1; }
fi
remote_url="$(git ls-remote --get-url "$remote_name" 2>/dev/null || git remote get-url "$remote_name")"

# Parse GitLab host and project path from remote URL
# Supports: git@host:path, ssh://git@host/path, https://host/path
host="" project_path=""
case "$remote_url" in
  git@*:* )
    # git@gitlab.com:group/project.git
    host="${remote_url#git@}"; host="${host%%:*}"
    project_path="${remote_url#*:}"; project_path="${project_path%.git}"
    ;;
  ssh://* )
    # ssh://git@gitlab.com[:port]/group/project.git
    host="$(printf '%s' "$remote_url" | sed -E 's|^ssh://([^/@]+@)?([^/:]+).*|\2|')"
    project_path="$(printf '%s' "$remote_url" | sed -E 's|^ssh://([^@]+@)?[^/]+/(.+?)(\.git)?$|\2|')"
    ;;
  http://* | https://* )
    # https://gitlab.com/group/project.git
    host="$(printf '%s' "$remote_url" | sed -E 's|^https?://([^/@]+).*|\1|')"
    project_path="$(printf '%s' "$remote_url" | sed -E 's|^https?://[^/]+/(.+?)(\.git)?$|\1|')"
    ;;
  * )
    echo "Error: unsupported remote URL format: $remote_url" >&2
    exit 1
    ;;
esac

[ -n "$host" ] && [ -n "$project_path" ] || { echo "Error: failed to parse remote URL." >&2; exit 1; }

# Build GitLab API base URL (use env var if set, else derive from remote host)
base_url="${GITLAB_BASE_URL:-https://$host}"
# URL-encode slashes in project path for API (e.g., group/project -> group%2Fproject)
project_id_encoded="${project_path//\//%2F}"

# Query GitLab API for the most recent open MR from current branch
list_url="$base_url/api/v4/projects/$project_id_encoded/merge_requests"
mr_json="$(curl -sS -G -H "$auth_header" \
  --data-urlencode "state=opened" \
  --data-urlencode "source_branch=$branch" \
  --data-urlencode "order_by=created_at" \
  --data-urlencode "sort=desc" \
  --data-urlencode "per_page=1" \
  "$list_url")"

# Extract MR IID and title from JSON response
# Use jq if available, otherwise fall back to sed parsing
iid="" title=""
if command -v jq >/dev/null 2>&1; then
  iid="$(printf '%s' "$mr_json" | jq -r '.[0].iid // empty')"
  title="$(printf '%s' "$mr_json" | jq -r '.[0].title // empty')"
else
  iid="$(printf '%s\n' "$mr_json" | sed -n 's/.*"iid":[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n1)"
  title="$(printf '%s\n' "$mr_json" | sed -n 's/.*"title":"\([^"]*\)".*/\1/p' | head -n1)"
fi

# Exit if no open MR found for this branch
if [ -z "$iid" ] || [ -z "$title" ]; then
  echo "No opened MR found for branch '$branch'."
  exit 0
fi

# Remove Draft/WIP prefix from title (case-insensitive)
# Examples removed: "Draft: ", "draft: ", "WIP: ", "wip: ", "Draft ", "WIP "
strip_draft_prefix() {
  printf '%s' "$1" | sed -E 's/^[[:space:]]*([Dd][Rr][Aa][Ff][Tt]|[Ww][Ii][Pp])[: ]+[[:space:]]*//'
}

# Check if title already has Draft/WIP prefix (case-insensitive)
is_draft_title() {
  case "$1" in
    [Dd][Rr][Aa][Ff][Tt]:*|[Dd][Rr][Aa][Ff][Tt]\ *|WIP:*|WIP\ *|[Ww][Ii][Pp]:*|[Ww][Ii][Pp]\ *) return 0 ;;
    *) return 1 ;;
  esac
}

# Determine new title based on desired draft state
new_title="$title"
if [ "$draft_value" = "true" ]; then
  # Adding draft prefix
  if is_draft_title "$title"; then
    echo "MR !${iid} already marked as draft by title."
    exit 0
  fi
  new_title="Draft: $title"
else
  # Removing draft prefix
  stripped="$(strip_draft_prefix "$title")"
  if [ "$stripped" = "$title" ]; then
    echo "MR !${iid} already not draft by title."
    exit 0
  fi
  new_title="$stripped"
fi

# Update MR title via GitLab REST API
# Reference: PUT /projects/:id/merge_requests/:merge_request_iid
update_url="$base_url/api/v4/projects/$project_id_encoded/merge_requests/$iid"
resp_file="$(mktemp -t mrupd.XXXXXX.json)"
http_code="$(
  curl -sS -o "$resp_file" -w '%{http_code}' -X PUT \
    -H "$auth_header" \
    "$update_url" \
    --data-urlencode "title=${new_title}"
)"

# Check for successful update (200 OK)
if [ "$http_code" != "200" ]; then
  echo "Error: failed to update MR !${iid} title (HTTP $http_code)" >&2
  cat "$resp_file" >&2 || true
  rm -f "$resp_file"
  exit 1
fi

echo "Updated MR !${iid} title -> '${new_title}'."
rm -f "$resp_file"

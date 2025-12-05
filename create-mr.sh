#!/usr/bin/env bash
set -euo pipefail

# Requirements:
# - Env: GITLAB_TOKEN (or GITLAB_PRIVATE_TOKEN or GL_TOKEN) OR GITLAB_OAUTH_TOKEN
# - nvim installed
# - Runs inside a git repo with a configured remote (defaults to 'origin')
# - Must be on a branch (not detached HEAD)
#
# Optional env:
# - GITLAB_BASE_URL (e.g. https://gitlab.mycompany.com). If unset, derived from remote host.
#
# Usage:
#   create-mr [\"MR title\"] [-t target_branch] [-r remote]
#
# Behavior:
# - Source branch: current branch (must not be detached HEAD)
# - Title: if not provided, auto-generated from branch name (extracts ticket key, formats rest)
# - Target branch: uses -t/--target if provided, else origin HEAD, else main, else master, else API default
# - Remote: uses -r/--remote if provided, else 'origin'
# - Opens nvim with .gitlab/merge_request_templates/default.md prefilled (or empty file if template missing)
# - If editor closed without saving, aborts without creating MR
# - On save, creates the MR via GitLab REST API with:
#   * title (provided or auto-generated)
#   * source_branch (current branch)
#   * target_branch (as determined above)
#   * remove_source_branch=true
#   * description (from edited template file)
# - Outputs the MR web URL on success

source ~/.bash/utils/gitlab/env.sh

usage() {
  echo "Usage: $0 [\"MR title\"] [-t target_branch] [-r remote]" >&2
  exit 2
}

# Parse optional title argument (first positional arg if not starting with -)
if [ $# -gt 0 ] && [[ "${1-}" != -* ]]; then
  title="$1"
  shift
else
  title=""
fi

# Initialize option variables with defaults
target_branch_override=""
remote_name="origin"

# Parse command-line options
while [ $# -gt 0 ]; do
  case "$1" in
  -t | --target)
    shift
    [ $# -gt 0 ] || usage
    target_branch_override="$1"
    ;;
  -r | --remote)
    shift
    [ $# -gt 0 ] || usage
    remote_name="$1"
    ;;
  -*)
    usage
    ;;
  *) ;;
  esac
  shift || true
done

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

# Validate required tools and repository
command -v nvim >/dev/null 2>&1 || {
  echo "Error: nvim is required." >&2
  exit 127
}
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
  echo "Error: not inside a git repository." >&2
  exit 1
}

# Auto-generate MR title from branch name if not provided
# Extracts ticket key (e.g., PROJ-123) and formats the rest as title case
format_mr_title() {
  local raw="$1"
  # Extract branch name, handling refs/... format
  local name="${raw##*/}"
  name="${name%%.git}"

  # Extract ticket key (e.g., PROJ-123) and description from branch name
  local key="" rest=""
  if [[ "$name" =~ ^([A-Za-z]+-[0-9]+)-(.*)$ ]]; then
    # Format: PROJ-123-description-text
    key="${BASH_REMATCH[1]}"
    rest="${BASH_REMATCH[2]}"
  elif [[ "$name" =~ ^([A-Za-z]+-[0-9]+)$ ]]; then
    # Format: PROJ-123 (no description)
    key="${BASH_REMATCH[1]}"
    rest=""
  else
    # No ticket key, use entire branch name
    rest="$name"
  fi

  # Normalize: uppercase ticket key, replace separators with spaces
  [ -n "$key" ] && key="$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')"
  rest="${rest//-/ }"
  rest="${rest//_/ }"
  rest="$(printf '%s' "$rest" | tr -s ' ')"

  # Convert description to title case
  local titled=""
  if [ -n "$rest" ]; then
    titled="$(printf '%s\n' "$rest" | awk '{for(i=1;i<=NF;i++){ $i=toupper(substr($i,1,1)) tolower(substr($i,2)) } print }')"
  fi

  # Combine key and description, or return whichever is available
  if [ -n "$key" ] && [ -n "$titled" ]; then
    printf '%s: %s\n' "$key" "$titled"
  elif [ -n "$key" ]; then
    printf '%s\n' "$key"
  else
    printf '%s\n' "$titled"
  fi
}

# Get current branch name (source branch for MR)
source_branch="$(git symbolic-ref --quiet --short HEAD || true)"
[ -n "$source_branch" ] || {
  echo "Error: detached HEAD; checkout a branch." >&2
  exit 1
}

# Auto-generate title from branch name if not provided
[ -z "$title" ] && title="$(format_mr_title "$source_branch")"

# Validate and get remote URL
if ! git remote get-url "$remote_name" >/dev/null 2>&1; then
  echo "Error: remote '$remote_name' not found." >&2
  exit 1
fi
remote_url="$(git ls-remote --get-url "$remote_name" 2>/dev/null || git remote get-url "$remote_name")"

# Parse GitLab host and project path from remote URL
# Supports: git@host:path, ssh://git@host/path, https://host/path
host=""
project_path=""
case "$remote_url" in
git@*:*)
  # git@gitlab.com:group/project.git
  host="${remote_url#git@}"
  host="${host%%:*}"
  project_path="${remote_url#*:}"
  project_path="${project_path%.git}"
  ;;
ssh://*)
  # ssh://git@gitlab.com[:port]/group/project.git
  host="$(printf '%s' "$remote_url" | sed -E 's|^ssh://([^/@]+@)?([^/:]+).*|\2|')"
  project_path="$(printf '%s' "$remote_url" | sed -E 's|^ssh://([^@]+@)?[^/]+/(.+?)(\.git)?$|\2|')"
  ;;
http://* | https://*)
  # https://gitlab.com/group/project.git
  host="$(printf '%s' "$remote_url" | sed -E 's|^https?://([^/@]+).*|\1|')"
  project_path="$(printf '%s' "$remote_url" | sed -E 's|^https?://[^/]+/(.+?)(\.git)?$|\1|')"
  ;;
*)
  echo "Error: unsupported remote URL format: $remote_url" >&2
  exit 1
  ;;
esac

[ -n "$host" ] && [ -n "$project_path" ] || {
  echo "Error: failed to parse remote URL." >&2
  exit 1
}

# Build GitLab API base URL (use env var if set, else derive from remote host)
base_url="${GITLAB_BASE_URL:-https://$host}"
# URL-encode slashes in project path for API (e.g., group/project -> group%2Fproject)
project_id_encoded="${project_path//\//%2F}"

# Determine target branch for merge request
# Priority: 1) -t override, 2) remote HEAD, 3) local main, 4) local master, 5) API default
if [ -n "$target_branch_override" ]; then
  target_branch="$target_branch_override"
else
  # Check remote HEAD (e.g., origin/HEAD -> main)
  origin_head="$(git symbolic-ref --quiet "refs/remotes/${remote_name}/HEAD" 2>/dev/null || true)"
  if [ -n "$origin_head" ]; then
    target_branch="${origin_head##refs/remotes/${remote_name}/}"
  elif git show-ref --verify --quiet "refs/heads/main"; then
    target_branch="main"
  elif git show-ref --verify --quiet "refs/heads/master"; then
    target_branch="master"
  else
    # Fallback: query GitLab API for project's default branch
    api_default="$(curl -sS -H "$auth_header" "$base_url/api/v4/projects/$project_id_encoded" | sed -n 's/.*"default_branch":"\([^"]*\)".*/\1/p' | head -n1 || true)"
    target_branch="${api_default:-main}"
  fi
fi

# Create temporary file with specified extension
# Usage: create_temp_file <prefix> <extension> [use_temp_dir]
#   prefix: prefix for temp file (e.g., "tmp" or "mrresp")
#   extension: file extension to add (e.g., "md" or "json", without leading dot)
#   use_temp_dir: if "true", uses mktemp -t (temp directory), else creates in current dir
# Returns: path to created temp file (via stdout)
create_temp_file() {
  local prefix="$1"
  local extension="$2"
  local use_temp_dir="${3:-false}"
  local temp_file

  if [ "$use_temp_dir" = "true" ]; then
    # Use system temp directory with prefix
    temp_file="$(mktemp -t "$prefix")"
  else
    # Create in current directory with X's at end
    temp_file="$(mktemp "${prefix}.XXXXXX")"
  fi

  # Rename to add extension (mktemp requires X's at end, so we add extension after)
  local temp_file_with_ext="${temp_file}.${extension}"
  mv "$temp_file" "$temp_file_with_ext"
  printf '%s\n' "$temp_file_with_ext"
}

# Prepare MR description template for editing
repo_root="$(git rev-parse --show-toplevel)"
template_path="$repo_root/.gitlab/merge_request_templates/default.md"

# Create temporary file for description editing
tmpfile="$(create_temp_file "tmp" "md")"
cleanup() { rm -f "$tmpfile" >/dev/null 2>&1 || true; }
trap cleanup EXIT

# Load template if it exists, otherwise start with empty file
if [ -f "$template_path" ]; then
  cp "$template_path" "$tmpfile"
else
  : >"$tmpfile"
fi

# Cross-platform mtime function (macOS uses stat -f, Linux uses stat -c)
get_mtime() {
  if stat -f %m "$1" >/dev/null 2>&1; then
    stat -f %m "$1"
  else
    stat -c %Y "$1"
  fi
}

# Open editor and detect if user saved changes (by comparing mtime)
before_mtime="$(get_mtime "$tmpfile")"
nvim "$tmpfile"
after_mtime="$(get_mtime "$tmpfile")"

# Abort if editor was closed without saving
if [ "$after_mtime" = "$before_mtime" ]; then
  echo "Aborted: editor closed without write. No MR created."
  exit 0
fi

# Create merge request via GitLab REST API
# Reference: POST /projects/:id/merge_requests
# Uses form-encoded data with --data-urlencode to safely handle newlines in description
response_file="$(create_temp_file "mrresp" "json" "true")"
trap 'rm -f "$tmpfile" "$response_file"' EXIT

http_code="$(
  curl -sS -o "$response_file" -w '%{http_code}' -X POST \
    -H "$auth_header" \
    "$base_url/api/v4/projects/$project_id_encoded/merge_requests" \
    --data-urlencode "title=${title}" \
    --data "source_branch=${source_branch}" \
    --data "target_branch=${target_branch}" \
    --data "remove_source_branch=true" \
    --data-urlencode "description@${tmpfile}"
)"

# Check for successful creation (201 Created) or update (200 OK)
if [ "$http_code" != "201" ] && [ "$http_code" != "200" ]; then
  echo "Error: failed to create MR (HTTP $http_code)" >&2
  cat "$response_file" >&2 || true
  exit 1
fi

# Extract MR web URL from JSON response (using sed, no jq dependency)
mr_url="$(sed -n 's/.*"web_url":"\([^"]*\)".*/\1/p' "$response_file" | head -n1)"

echo "Created MR:"
if [ -n "$mr_url" ]; then
  echo "$mr_url"
else
  cat "$response_file"
fi

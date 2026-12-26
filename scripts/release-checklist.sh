#!/usr/bin/env bash
set -euo pipefail

ITEMS="iphone older-release mac-smoke setup what-changed"

usage() {
  cat >&2 <<'EOF'
Usage: scripts/release-checklist.sh record <commit> <item> <result> <note> <evidence-url>
       scripts/release-checklist.sh changes <commit>
       scripts/release-checklist.sh verify <sha>

  record   Save one result as the commit status release/<item>.
  changes  List the merges since the last final release.
  verify   Exit 0 only when every item on the commit passed, was skipped or ships anyway.

Items:   iphone older-release mac-smoke setup what-changed
Results: pass fail fail-ship skipped
EOF
  exit 64
}

resolve() {
  git rev-parse --verify --quiet "$1^{commit}"
}

changes() {
  local last_tag
  git fetch --tags --quiet origin
  last_tag="$(gh release view --json tagName --jq .tagName)"
  git --no-pager log --first-parent --oneline "$last_tag..$1"
}

record() {
  local sha="$1" item="$2" result="$3" note="$4" evidence_url="$5" state=success description
  case "$result" in
    pass | skipped) description="$result: $note" ;;
    fail-ship) description="fail, shipping: $note" ;;
    fail)
      state=failure
      description="fail: $note"
      ;;
  esac
  gh api --silent -X POST "repos/$REPO/statuses/$sha" -f state="$state" \
    -f context="release/$item" -f description="$description" -f target_url="$evidence_url"
  printf 'release/%s: %s %s\n' "$item" "$state" "$description"
  if [ "$result" = fail ]; then
    printf '%s failed. Merges since the last release:\n' "$item"
    changes "$sha"
  fi
}

verify() {
  local pages item status unfinished=""
  pages="$(gh api --paginate "repos/$REPO/commits/$1/status?per_page=100")"
  for item in $ITEMS; do
    status="$(jq -rs --arg context "release/$item" '
      [.[].statuses[] | select(.context == $context)][0] // {state: "missing"}
      | [.state, .description, .target_url] | map(. // empty) | join(" ")' <<<"$pages")"
    printf 'release/%s: %s\n' "$item" "$status"
    if [ "${status%% *}" != success ]; then unfinished="$unfinished release/$item"; fi
  done
  if [ -n "$unfinished" ]; then
    printf 'Release checklist is not finished on %s:%s\n' "$1" "$unfinished" >&2
    return 1
  fi
}

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
REPO='{owner}/{repo}'
REPO="${GITHUB_REPOSITORY:-$REPO}"

case "${1:-}:$#" in
  record:6)
    case " $ITEMS " in *" $3 "*) ;; *) usage ;; esac
    case "$4" in pass | fail | fail-ship | skipped) ;; *) usage ;; esac
    if [ -z "$5" ] || [ -z "$6" ]; then usage; fi
    sha="$(resolve "$2")" || usage
    record "$sha" "$3" "$4" "$5" "$6"
    ;;
  changes:2)
    sha="$(resolve "$2")" || usage
    changes "$sha"
    ;;
  verify:2)
    if ! sha="$(resolve "$2")"; then
      [[ "$2" =~ ^[0-9a-f]{40}$ ]] || usage
      sha="$2"
    fi
    verify "$sha"
    ;;
  *) usage ;;
esac

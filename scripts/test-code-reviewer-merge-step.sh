#!/usr/bin/env bash
# Runs the real merge step script from reusable-code-reviewer-auto-merge.yml against
# a fake `gh` and `curl`, one scenario per case. Needs jq, and python3 with PyYAML.
set -u
cd "$(dirname "$0")/.." || exit 1
WORKFLOW=.github/workflows/reusable-code-reviewer-auto-merge.yml
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

python3 - "$WORKFLOW" "$TMP/step.sh" <<'PY'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["auto-merge"]["steps"]
open(sys.argv[2], "w").write(next(s["run"] for s in steps if s.get("id") == "merge"))
PY

mkdir "$TMP/bin"
cat > "$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
# Fake gh. Each variable holds one response per line; the last line repeats.
# A response starting with "!" is an error: the rest goes to stderr, exit 1.
# Avoid names the step itself assigns: it would overwrite the exported value.
respond() { # variable-name
  local n line; n=$(($(cat "$STATE_DIR/$1" 2>/dev/null || echo 0) + 1)); echo "$n" > "$STATE_DIR/$1"
  line=$(printf '%s\n' "${!1}" | sed -n "${n}p"); [ -n "$line" ] || line=$(printf '%s\n' "${!1}" | tail -n1)
  case "$line" in "!"*) echo "${line#!}" >&2; exit 1 ;; *) printf '%s\n' "$line" ;; esac
}
URL=https://github.com/o/r/pull/1
case "$*" in
  "pr view $URL --json headRefOid,state") respond VIEW ;;
  "pr view $URL --json mergeStateStatus --jq .mergeStateStatus") respond MERGE_STATE ;;
  "pr view $URL --json autoMergeRequest --jq .autoMergeRequest // empty") respond STILL_ARMED ;;
  "pr merge --disable-auto $URL") echo disarm >> "$CALLS" ;;
  "api --paginate repos/o/r/pulls/1/reviews?per_page=100") respond REVIEWS ;;
  "api repos/o/r/branches/main") respond PROTECTION ;;
  "api --paginate repos/o/r/rules/branches/main?per_page=100") respond RULES ;;
  "pr checks $URL --json name,bucket") respond CHECKS ;;
  "api graphql -f id=NODE -f query="*enablePullRequestAutoMerge*) echo arm >> "$CALLS"; respond ARM ;;
  "pr merge --merge --match-head-commit aaa $URL") echo merge >> "$CALLS"; respond MERGE ;;
  *) echo "unexpected: gh $*" | tee -a "$CALLS" >&2; exit 1 ;;
esac
GH
cat > "$TMP/bin/curl" <<'CURL'
#!/bin/sh
[ -n "$CONFIGY" ] || exit 22
printf '%s' "$CONFIGY"
CURL
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/sleep"
chmod +x "$TMP/bin/gh" "$TMP/bin/curl" "$TMP/bin/sleep"

configy() { printf '{"unsupervisedAgentCode":%s,"additionalReviewers":[%s]}' "$1" "${2:-}"; }
review() { # who state [commit]
  local id
  case $1 in
    lucos-code-reviewer) id=264151378 ;; lucos-security) id=264791234 ;;
    lucos-site-reliability) id=264646982 ;; lucas42) id=428847 ;; *) id=1 ;;
  esac
  local login=$1; [ "$1" = lucas42 ] || login="$1[bot]"
  printf '{"user":{"login":"%s","id":%s},"state":"%s","commit_id":"%s"}' "$login" "$id" "$2" "${3:-aaa}"
}
reviews() { local IFS=,; printf '[%s]' "$*"; }
protection() { printf '{"protection":{"required_status_checks":{"contexts":%s}}}' "$1"; }

BOT=$(review lucos-code-reviewer APPROVED)
LUCAS=$(review lucas42 APPROVED)
SEC=$(review lucos-security APPROVED)
UNSUP=$(configy true)
SUP=$(configy false)
SECURITY=$(configy true '"lucos-security"')

fail=0
run_case() { # name expected_calls exit_code [VAR=val ...]
  local name=$1 want=$2 code=$3 rc got; shift 3
  rm -rf "$TMP/state"; mkdir "$TMP/state"; : > "$TMP/calls"
  env CONFIGY="$UNSUP" REVIEWS="$(reviews "$BOT")" VIEW='{"headRefOid":"aaa","state":"OPEN"}' \
    MERGE_STATE=CLEAN PROTECTION="$(protection '["test"]')" RULES='[]' CHECKS='[{"name":"test","bucket":"pass"}]' \
    ARM='{}' MERGE=merged STILL_ARMED= REVIEW_STATE=approved REVIEWER_LOGIN='lucos-code-reviewer[bot]' \
    AUTHOR_LOGIN='lucos-developer[bot]' AUTHOR_ID=264863480 "$@" \
    PATH="$TMP/bin:$PATH" CALLS="$TMP/calls" STATE_DIR="$TMP/state" GITHUB_TOKEN=x REPO=o/r REPO_NAME=r BASE_REF=main \
    PR_NUMBER=1 PR_NODE_ID=NODE PR_URL=https://github.com/o/r/pull/1 bash -e "$TMP/step.sh" > "$TMP/log" 2>&1
  rc=$?; got=$(paste -sd' ' "$TMP/calls")
  if [ "$got" = "$want" ] && [ "$rc" = "$code" ]; then echo "PASS: $name"
  else echo "FAIL: $name (calls='$got' want '$want', exit=$rc want $code)"; sed 's/^/    /' "$TMP/log"; fail=1; fi
}
expect_log() { grep -q "$1" "$TMP/log" || { echo "FAIL: log lacks '$1'"; fail=1; }; }

# Who has to approve
run_case "unsupervised, code reviewer approved: merges"         "merge" 0
run_case "supervised, only lucas42 approved: waits"             "disarm" 0 CONFIGY="$SUP" REVIEWS="$(reviews "$LUCAS")"
run_case "supervised, only code reviewer approved: waits"       "disarm" 0 CONFIGY="$SUP"
run_case "supervised, both approved: merges"                    "merge" 0 CONFIGY="$SUP" REVIEWS="$(reviews "$LUCAS" "$BOT")"
run_case "security required but not approved: waits"            "disarm" 0 CONFIGY="$SECURITY"
run_case "security required and approved: merges"               "merge" 0 CONFIGY="$SECURITY" REVIEWS="$(reviews "$SEC" "$BOT")"
run_case "SRE required and approved: merges"                    "merge" 0 CONFIGY="$(configy true '"lucos-site-reliability"')" REVIEWS="$(reviews "$BOT" "$(review lucos-site-reliability APPROVED)")"
run_case "right login, wrong id: waits"                         "disarm" 0 REVIEWS='[{"user":{"login":"lucos-code-reviewer[bot]","id":2},"state":"APPROVED","commit_id":"aaa"}]'

# Which review counts
run_case "a later comment keeps an approval"                    "merge" 0 REVIEWS="$(reviews "$BOT" "$(review lucos-code-reviewer COMMENTED)")"
run_case "a later change request revokes it"                    "disarm" 0 REVIEWS="$(reviews "$BOT" "$(review lucos-code-reviewer CHANGES_REQUESTED)")"
run_case "a dismissed approval doesn't count"                   "disarm" 0 REVIEWS="$(reviews "$(review lucos-code-reviewer DISMISSED)")"
run_case "reviews across pages are all read"                    "merge" 0 REVIEWS="$(reviews)$(reviews "$BOT")"
run_case "code reviewer's approval of an old commit counts"     "merge" 0 REVIEWS="$(reviews "$(review lucos-code-reviewer APPROVED old)")"
run_case "lucas42's approval of an old commit counts"           "merge" 0 CONFIGY="$SUP" REVIEWS="$(reviews "$(review lucas42 APPROVED old)" "$BOT")"
run_case "specialist's approval of an old commit doesn't"       "disarm" 0 CONFIGY="$SECURITY" REVIEWS="$(reviews "$(review lucos-security APPROVED old)" "$BOT")"

run_case "lucas42 requesting changes blocks, though not required" "disarm" 0 REVIEWS="$(reviews "$(review lucas42 CHANGES_REQUESTED)" "$BOT")"
run_case "an unrequired specialist requesting changes blocks"   "disarm" 0 REVIEWS="$(reviews "$(review lucos-security CHANGES_REQUESTED)" "$BOT")"
run_case "a dismissed change request no longer blocks"          "merge" 0 REVIEWS="$(reviews "$(review lucas42 DISMISSED)" "$BOT")"

# Events
run_case "changes requested: disarms"                           "disarm" 0 REVIEW_STATE=changes_requested
run_case "changes requested while configy is down: disarms"     "disarm" 0 REVIEW_STATE=changes_requested CONFIGY=
run_case "changes requested on a Dependabot PR: leaves it"      "" 0 REVIEW_STATE=changes_requested AUTHOR_LOGIN='dependabot[bot]' AUTHOR_ID=49699333
run_case "unsatisfied Dependabot PR: not disarmed"              "" 0 CONFIGY="$SUP" AUTHOR_LOGIN='dependabot[bot]' AUTHOR_ID=49699333
run_case "a comment never merges"                               "" 0 REVIEW_STATE=commented
run_case "disarming fails: fails"                               "disarm" 1 REVIEW_STATE=changes_requested STILL_ARMED='{"enabledAt":"x"}'

# Author exclusion
run_case "a specialist's own PR: code reviewer is enough"       "merge" 0 CONFIGY="$SECURITY" AUTHOR_LOGIN='lucos-security[bot]' AUTHOR_ID=264791234
expect_log "approver lucos-security excused"
run_case "nobody left after excluding the author: fails"        "disarm" 1 AUTHOR_LOGIN='lucos-code-reviewer[bot]' AUTHOR_ID=264151378
expect_log "no required approver is left"

# Policy lookup
run_case "configy unreachable: fails"                           "disarm" 1 CONFIGY=
run_case "no additionalReviewers field: fails"                  "disarm" 1 CONFIGY='{"unsupervisedAgentCode":true}'
run_case "no unsupervisedAgentCode field: fails"                "disarm" 1 CONFIGY='{"additionalReviewers":[]}'
run_case "an unknown additional reviewer: fails"                "disarm" 1 CONFIGY="$(configy true '"lucos-nobody"')"
expect_log "lucos-nobody"

# Reading the PR
run_case "reviews can't be read: fails"                         "" 1 REVIEWS='!HTTP 502'
run_case "a reviews response that isn't a list: fails"          "" 1 REVIEWS='{}'
run_case "an already merged PR: does nothing"                   "" 0 VIEW='{"headRefOid":"aaa","state":"MERGED"}'

# Required checks
run_case "checks still running: arms"                           "arm" 0 MERGE_STATE=BLOCKED
run_case "a required check failed: never merges"                "" 1 CHECKS='[{"name":"test","bucket":"fail"}]'
run_case "no required checks: merges on approval"               "merge" 0 PROTECTION="$(protection '[]')" MERGE_STATE=UNSTABLE CHECKS='[]'
run_case "branch settings can't be read: fails"                 "" 1 PROTECTION='!HTTP 403'
run_case "rules can't be read: fails"                           "" 1 RULES='!HTTP 403'

# Arming, merging and retries
run_case "changes requested while arming: disarms again"        "arm disarm" 0 MERGE_STATE=BLOCKED REVIEWS="$(reviews "$BOT")"$'\n'"$(reviews "$BOT" "$(review lucos-code-reviewer CHANGES_REQUESTED)")"
run_case "'clean status' when arming: merges next"              "arm merge" 0 MERGE_STATE=BLOCKED$'\n'CLEAN ARM='!gh: Pull request is in clean status'
run_case "'unstable status' when arming: merges next"           "arm merge" 0 MERGE_STATE=BLOCKED$'\n'UNSTABLE ARM='!gh: Pull request is in unstable status'
run_case "merged by another run while arming: succeeds"         "arm" 0 MERGE_STATE=UNKNOWN VIEW='{"headRefOid":"aaa","state":"OPEN"}'$'\n''{"headRefOid":"aaa","state":"MERGED"}' ARM='!gh: Pull request Pull request is already merged'
run_case "auto-merge turned off: fails, never merges"           "arm" 1 MERGE_STATE=BLOCKED$'\n'CLEAN ARM='!gh: Auto merge is not allowed for this repository'
run_case "'Base branch was modified': merges next"              "merge merge" 0 MERGE='!GraphQL: Base branch was modified. Review and try the merge again.'$'\n'merged
run_case "head moved on merge: re-evaluates the specialist"     "merge disarm" 0 CONFIGY="$SECURITY" REVIEWS="$(reviews "$SEC" "$BOT")" MERGE='!GraphQL: Head branch was modified. Review and try the merge again.' VIEW='{"headRefOid":"aaa","state":"OPEN"}'$'\n''{"headRefOid":"bbb","state":"OPEN"}'
run_case "any other merge error: fails"                         "merge" 1 MERGE='!GraphQL: something else'
run_case "attempts run out: fails"                              "merge merge merge merge merge" 1 MERGE='!GraphQL: Base branch was modified'

if grep -v '^ *#' "$WORKFLOW" | grep -q 'pr merge --auto'; then echo "FAIL: the workflow uses gh pr merge --auto"; fail=1; fi
exit $fail

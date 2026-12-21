#!/usr/bin/env bash
# Runs the real merge step script from reusable-dependabot-auto-merge.yml
# against a fake `gh`, one scenario per case. Needs jq, and python3 with PyYAML.
set -u
cd "$(dirname "$0")/.." || exit 1
WORKFLOW=.github/workflows/reusable-dependabot-auto-merge.yml
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

python3 - "$WORKFLOW" "$TMP/step.sh" <<'PY'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["dependabot"]["steps"]
open(sys.argv[2], "w").write(next(s["run"] for s in steps if s.get("id") == "arm"))
PY

mkdir "$TMP/bin"
cat > "$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
# Fake gh. Each variable holds one response per line; the last line repeats.
# A response starting with "!" is an error: the rest goes to stderr, exit 1.
# Avoid names the step itself assigns: it would overwrite the exported value.
respond() { # variable-name
  local n line; n=$(($(cat "$STATE/$1" 2>/dev/null || echo 0) + 1)); echo "$n" > "$STATE/$1"
  line=$(printf '%s\n' "${!1}" | sed -n "${n}p"); [ -n "$line" ] || line=$(printf '%s\n' "${!1}" | tail -n1)
  case "$line" in "!"*) echo "${line#!}" >&2; exit 1 ;; *) printf '%s\n' "$line" ;; esac
}
case "$*" in
  "pr view https://github.com/o/r/pull/1 --json headRefOid,state") respond VIEW ;;
  "pr view https://github.com/o/r/pull/1 --json mergeStateStatus --jq .mergeStateStatus") respond MERGE_STATE ;;
  "api repos/o/r/branches/main") respond PROTECTION ;;
  "api --paginate repos/o/r/rules/branches/main?per_page=100") respond RULES ;;
  "pr checks https://github.com/o/r/pull/1 --json name,bucket") respond CHECKS ;;
  "api graphql -f id=NODE -f head=aaa -f query="*enablePullRequestAutoMerge*'expectedHeadOid: $head'*) echo arm >> "$CALLS"; respond ARM ;;
  "pr merge --merge --match-head-commit aaa https://github.com/o/r/pull/1") echo merge >> "$CALLS"; respond MERGE ;;
  *) echo "unexpected: gh $*" | tee -a "$CALLS" >&2; exit 1 ;;
esac
GH
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/sleep"
chmod +x "$TMP/bin/gh" "$TMP/bin/sleep"

protection() { printf '{"protection":{"required_status_checks":{"contexts":%s}}}' "$1"; }
UNSTABLE_ERR='!gh: Pull request Pull request is in unstable status'
BASE_ERR='!GraphQL: Base branch was modified. Review and try the merge again. (mergePullRequest)'
GREEN='[{"name":"test","bucket":"pass"},{"name":"build","bucket":"skipping"},{"name":"extra","bucket":"fail"}]'
RULESET='[{"type":"deletion"},{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"ruled"}]}}]'

fail=0
run_case() { # name expected_calls exit_code [VAR=val ...]
  local name=$1 want=$2 code=$3 rc got; shift 3
  rm -rf "$TMP/state"; mkdir "$TMP/state"; : > "$TMP/calls"
  env VIEW='{"headRefOid":"aaa","state":"OPEN"}' MERGE_STATE=UNSTABLE PROTECTION="$(protection '["test","build"]')" \
    RULES='[]' CHECKS="$GREEN" ARM='{}' MERGE=merged "$@" \
    PATH="$TMP/bin:$PATH" CALLS="$TMP/calls" STATE="$TMP/state" GITHUB_TOKEN=x REPO=o/r BASE_REF=main PR_NODE_ID=NODE \
    PR_URL=https://github.com/o/r/pull/1 EVENT_HEAD_SHA=aaa bash -e "$TMP/step.sh" > "$TMP/log" 2>&1
  rc=$?; got=$(paste -sd' ' "$TMP/calls")
  if [ "$got" = "$want" ] && [ "$rc" = "$code" ]; then echo "PASS: $name"
  else echo "FAIL: $name (calls='$got' want '$want', exit=$rc want $code)"; sed 's/^/    /' "$TMP/log"; fail=1; fi
}

run_case "checks still running: arms"                    "arm"   0 MERGE_STATE=BLOCKED CHECKS='!no checks reported on the branch'
run_case "an unknown merge state: arms"                  "arm"   0 MERGE_STATE=UNKNOWN
for s in CLEAN UNSTABLE HAS_HOOKS; do
  run_case "$s with required checks passed: merges"      "merge" 0 MERGE_STATE=$s
done
run_case "no required checks: merges"                    "merge" 0 "PROTECTION=$(protection '[]')" MERGE_STATE=BLOCKED CHECKS='[]'
run_case "an already merged PR: does nothing"            ""      0 VIEW='{"headRefOid":"aaa","state":"MERGED"}'

run_case "the head moved: does nothing"                  ""      0 VIEW='{"headRefOid":"bbb","state":"OPEN"}'
run_case "the head moved between attempts: stops"        "merge" 0 "MERGE=$BASE_ERR" VIEW='{"headRefOid":"aaa","state":"OPEN"}'$'\n''{"headRefOid":"bbb","state":"OPEN"}'
run_case "the head can't be read: fails"                 ""      1 VIEW='!HTTP 502'

for b in fail pending cancel; do
  run_case "a required check with bucket $b: fails"      ""      1 CHECKS='[{"name":"test","bucket":"pass"},{"name":"build","bucket":"'$b'"}]'
done
run_case "a missing required check: fails"               ""      1 CHECKS='[{"name":"test","bucket":"pass"}]'
run_case "no checks reported at all: fails"              ""      1 CHECKS="!no checks reported on the 'x' branch"
run_case "same-named entries must all pass: fails"       ""      1 CHECKS='[{"name":"test","bucket":"pass"},{"name":"test","bucket":"fail"},{"name":"build","bucket":"pass"}]'
run_case "a check that passes on a later attempt: merges" "merge" 0 CHECKS='[{"name":"test","bucket":"pending"}]'$'\n'"$GREEN"
run_case "check results can't be read: fails"            ""      1 CHECKS='!HTTP 502'

run_case "a ruleset-only check that is missing: fails"   ""      1 "PROTECTION=$(protection '[]')" "RULES=$RULESET"
run_case "a ruleset-only check still running: arms"      "arm"   0 "PROTECTION=$(protection '[]')" "RULES=$RULESET" MERGE_STATE=BLOCKED
run_case "a ruleset-only check that passed: merges"      "merge" 0 "PROTECTION=$(protection '[]')" "RULES=$RULESET" CHECKS='[{"name":"ruled","bucket":"pass"}]'

run_case "the protection call fails: fails"              ""      1 PROTECTION='!HTTP 403'
run_case "the rules call fails: fails"                   ""      1 "PROTECTION=$(protection '[]')" RULES='!HTTP 403'
run_case "null contexts: fails"                          ""      1 "PROTECTION=$(protection null)"
run_case "missing contexts: fails"                       ""      1 PROTECTION='{"protection":{}}'
run_case "a rules response that isn't a list: fails"     ""      1 "PROTECTION=$(protection '[]')" RULES='{}'
run_case "a required-checks rule with no list: fails"    ""      1 "PROTECTION=$(protection '[]')" RULES='[{"type":"required_status_checks"}]'
run_case "the merge state can't be read: fails"          ""      1 MERGE_STATE='!HTTP 502'

run_case "'unstable status' when arming: merges next"    "arm merge"   0 MERGE_STATE=BLOCKED$'\n'UNSTABLE "ARM=$UNSTABLE_ERR"
run_case "'unstable status', but a check failed: fails"  "arm"         1 MERGE_STATE=BLOCKED$'\n'UNSTABLE "ARM=$UNSTABLE_ERR" CHECKS='[]'
run_case "'Base branch was modified': merges next"       "merge merge" 0 "MERGE=$BASE_ERR"$'\n'merged
run_case "auto-merge turned off: fails, never merges"    "arm"         1 MERGE_STATE=BLOCKED$'\n'UNSTABLE ARM='!gh: Auto merge is not allowed for this repository'
run_case "any other merge error: fails"                  "merge"       1 MERGE='!GraphQL: Head branch was modified (mergePullRequest)'
run_case "attempts run out arming: fails"                "arm arm arm arm arm"           1 MERGE_STATE=BLOCKED "ARM=$UNSTABLE_ERR"
run_case "attempts run out merging: fails"               "merge merge merge merge merge" 1 "MERGE=$BASE_ERR"

if grep -v '^ *#' "$WORKFLOW" | grep -q 'pr merge --auto'; then echo "FAIL: the workflow uses gh pr merge --auto"; fail=1; fi
exit $fail

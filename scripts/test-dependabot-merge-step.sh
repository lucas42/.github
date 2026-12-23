#!/usr/bin/env bash
# Runs the real merge step script from reusable-dependabot-auto-merge.yml
# against a fake `gh`, one scenario per case. Needs jq, and python3 with PyYAML.
set -u
cd "$(dirname "$0")/.." || exit 1
WORKFLOW=.github/workflows/reusable-dependabot-auto-merge.yml
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

python3 - "$WORKFLOW" "$TMP/step.sh" "$TMP/prerelease.sh" <<'PY'
import sys, yaml
steps = yaml.safe_load(open(sys.argv[1]))["jobs"]["dependabot"]["steps"]
open(sys.argv[2], "w").write(next(s["run"] for s in steps if s.get("id") == "arm"))
open(sys.argv[3], "w").write(next(s["run"] for s in steps if s.get("id") == "prerelease"))
assert next(s["if"] for s in steps if s.get("id") == "arm") == "steps.prerelease.outputs.found == 'false'"
PY
[ $? = 0 ] || { echo "FAIL: could not extract the steps"; exit 1; }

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
  "api --paginate repos/o/r/pulls/1/files?per_page=100 --jq .[]") respond FILES ;;
  "api repos/o/r/pulls/1 --jq .changed_files") respond COUNT ;;
  "pr merge --disable-auto https://github.com/o/r/pull/1") echo disarm >> "$CALLS"; respond DISARM ;;
  "pr close https://github.com/o/r/pull/1 --comment "*) echo close >> "$CALLS"; respond CLOSE ;;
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
run_case "merged by another run while arming: succeeds"  "arm"         0 MERGE_STATE=UNKNOWN VIEW='{"headRefOid":"aaa","state":"OPEN"}'$'\n''{"headRefOid":"aaa","state":"MERGED"}' ARM='!gh: Pull request Pull request is already merged'
run_case "auto-merge turned off: fails, never merges"    "arm"         1 MERGE_STATE=BLOCKED$'\n'UNSTABLE ARM='!gh: Auto merge is not allowed for this repository'
run_case "any other merge error: fails"                  "merge"       1 MERGE='!GraphQL: Head branch was modified (mergePullRequest)'
run_case "attempts run out arming: fails"                "arm arm arm arm arm"           1 MERGE_STATE=BLOCKED "ARM=$UNSTABLE_ERR"
run_case "attempts run out merging: fails"               "merge merge merge merge merge" 1 "MERGE=$BASE_ERR"

patch_of() { # filename added-line [changes]
  jq -cn --arg f "$1" --arg l "$2" '{filename: $f, changes: 2, patch: ("@@ -1 +1 @@\n-FROM python:3.15.1-alpine\n" + $l)}'
}
run_prerelease() { # name expected_calls exit_code found [VAR=val ...]
  local name=$1 want=$2 code=$3 found=$4 rc got out; shift 4
  rm -rf "$TMP/state"; mkdir "$TMP/state"; : > "$TMP/calls"; : > "$TMP/output"
  env FILES="$(patch_of Dockerfile '+FROM python:3.15.2-alpine')" COUNT=1 DISARM=ok CLOSE=ok "$@" \
    PATH="$TMP/bin:$PATH" CALLS="$TMP/calls" STATE="$TMP/state" GITHUB_OUTPUT="$TMP/output" GITHUB_TOKEN=x REPO=o/r \
    PR_NUMBER=1 PR_URL=https://github.com/o/r/pull/1 bash -e "$TMP/prerelease.sh" > "$TMP/log" 2>&1
  rc=$?; got=$(paste -sd' ' "$TMP/calls"); out=$(cat "$TMP/output")
  if [ "$got" = "$want" ] && [ "$rc" = "$code" ] && [ "$out" = "$found" ]; then echo "PASS: $name"
  else echo "FAIL: $name (calls='$got' want '$want', exit=$rc want $code, output='$out' want '$found')"; sed 's/^/    /' "$TMP/log"; fail=1; fi
}

for line in '+FROM python:3.16.0a3-alpine' '+FROM python:3.15.0b2' '+FROM php:8.5.0RC1-apache' '+FROM docker.io/library/python:3.16.0alpha1 AS build' \
  '+FROM nginx:1.31.0rc1' '+FROM golang:1.27rc1-alpine' '+FROM node:27.0.0-rc.1' '+FROM postgres:18beta1' '+FROM erlang:29.0-rc1' \
  '+FROM eclipse-temurin:26-ea-jdk' '+FROM mariadb:12.0-rc' '+FROM --platform=$BUILDPLATFORM golang:1.27rc1 AS build' \
  '+from golang:1.27rc1' '+FROM golang:1.27rc1@sha256:abc123'; do
  run_prerelease "pre-release ${line#+FROM }: closes" "disarm close" 0 found=true "FILES=$(patch_of app/Dockerfile "$line")"
done
for line in '+FROM python:3.15.3-alpine' '+FROM php:8.4.12-apache-bookworm' '+FROM golang:1.27.1-alpine3.22' '+FROM postgres:16-bookworm' \
  '+FROM maven:3.9.11-eclipse-temurin-25 AS build' '+FROM eclipse-temurin:25.0.5.1_2-jdk-alpine' '+FROM clojure:temurin-27-lein-2.13.1' \
  '+FROM debian:trixie-20261201-slim' '+FROM registry.example:5000/a/b:1.2.3' '+FROM alpine' '+FROM python:3.15.3 AS rc1' '+# FROM golang:1.27rc1'; do
  run_prerelease "${line#+FROM }: left to merge" "" 0 found=false "FILES=$(patch_of Dockerfile "$line")"
done
for line in '+    image: mariadb:13.0.1-rc' '+    image: "getmeili/meilisearch:v1.61.0-rc.1@sha256:abc123"' "+    image: 'quay.io/oauth2-proxy/oauth2-proxy:v7.16.0-rc1'"; do
  for file in docker-compose.yml test/gate/compose.yaml; do
    run_prerelease "${line#+    } in $file: closes" "disarm close" 0 found=true "FILES=$(patch_of $file "$line")"
  done
done
for line in '+    image: mariadb:13.1.2' '+    image: getmeili/meilisearch:v1.60.2@sha256:abc123' '+    image: lucas42/app:${VERSION:-latest}' \
  '+    # image: mariadb:13.0.1-rc' '+    image: nginx:1.29.0 # was 1.29.0-rc1'; do
  run_prerelease "${line#+    }: left to merge" "" 0 found=false "FILES=$(patch_of docker-compose.yml "$line")"
done
run_prerelease "an image line outside a compose file: left to merge" "" 0 found=false \
  "FILES=$(patch_of .circleci/config.yml '+      image: cimg/base:1.0.0-rc1')"
run_prerelease "a compose file with no patch: fails"    "disarm"             1 "" 'FILES={"filename":"docker-compose.yml","changes":2}'
run_prerelease "a pre-release being replaced: left to merge" "" 0 found=false \
  'FILES={"filename":"Dockerfile","changes":2,"patch":"-FROM python:3.16.0a3\n+FROM python:3.15.3"}'
run_prerelease "a pre-release in one of several files: closes" "disarm close" 0 found=true COUNT=2 \
  "FILES=$(patch_of Dockerfile '+FROM python:3.15.3') $(patch_of worker/Dockerfile '+FROM python:3.16.0a3')"
run_prerelease "the changes can't be read: fails"        "disarm"             1 "" FILES='!HTTP 502'
run_prerelease "the file count can't be read: fails"     "disarm"             1 "" COUNT='!HTTP 502'
run_prerelease "files missing from the list: fails"      "disarm"             1 "" COUNT=2
run_prerelease "a Dockerfile with no patch: fails"       "disarm"             1 "" 'FILES={"filename":"Dockerfile","changes":2}'
run_prerelease "a lockfile with no patch: left to merge" ""             0 found=false 'FILES={"filename":"package-lock.json","changes":30000}'
run_prerelease "closing fails: fails"                    "disarm close disarm" 1 "" CLOSE='!HTTP 502' "FILES=$(patch_of Dockerfile '+FROM python:3.16.0a3')"
run_prerelease "disarming fails: still closes"           "disarm close" 0 found=true DISARM='!not armed' "FILES=$(patch_of Dockerfile '+FROM python:3.16.0a3')"

if grep -v '^ *#' "$WORKFLOW" | grep -q 'pr merge --auto'; then echo "FAIL: the workflow uses gh pr merge --auto"; fail=1; fi
exit $fail

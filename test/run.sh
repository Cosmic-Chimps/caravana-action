#!/usr/bin/env bash
# Tests for caravana-deploy.sh against test/fake_caravana.py.
#
#   bash test/run.sh
#
# Each case starts the fake on a free port with a scenario, runs the script
# with GitHub-like environment variables, and checks the exit code, the
# step's output, the outputs file, the job summary and the requests the fake
# saw. After every case it also checks that the token appears nowhere it
# shouldn't: not in the log, outputs, summary, request paths, or any process
# command line sampled while the script ran.
#
# Needs bash, curl, jq and python3. Works with bash 3.2 (macOS).
# SC2016: backticks in single quotes are literal Markdown. SC2163: "export \"$@\"" exports the VAR=value words.
# shellcheck disable=SC2016,SC2163
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$(dirname "$here")/caravana-deploy.sh"
tmp="$(mktemp -d)"
fake_pid=""
sampler_pid=""

cleanup() {
  [ -n "$fake_pid" ] && kill "$fake_pid" 2> /dev/null
  [ -n "$sampler_pid" ] && kill "$sampler_pid" 2> /dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT

TOKEN="cvat_TESTTOKEN0123456789abcdefghijklmnopqrstuvwxyzABCDEF"
IMG="ghcr.io/acme/web@sha256:$(printf 'd%.0s' $(seq 1 64))"
REV="0123456789abcdef"

failures=0
checks=0
pass() { checks=$((checks + 1)); }
fail() {
  checks=$((checks + 1))
  failures=$((failures + 1))
  echo "  FAIL [$case_name] $1"
  [ -n "${2:-}" ] && echo "       $2"
  return 0
}

# --------------------------------------------------------------- scenario

cat > "$tmp/base.json" << EOF
{
  "token": "$TOKEN",
  "delay": 0,
  "app": {
    "defined": true,
    "revision": "$REV",
    "app": {
      "id": "web",
      "source": {"kind": "image"},
      "services": [
        {"name": "web", "image": "ghcr.io/acme/web:latest", "port": 8080, "env": {"A": "1"}}
      ]
    }
  },
  "deploy": {"final": "healthy", "polls": 1, "warnings": []},
  "promote": {"target": "shop--production--web", "final": "healthy", "polls": 1}
}
EOF

cat > "$tmp/def.json" << 'EOF'
{"source": {"kind": "image"}, "services": [{"name": "web", "image": "ghcr.io/acme/web:placeholder", "port": 9999}]}
EOF
cat > "$tmp/def2.json" << 'EOF'
{"source": {"kind": "image"}, "services": [{"name": "web", "image": "a/web:1"}, {"name": "worker", "image": "a/worker:1"}]}
EOF
echo 'this is not json' > "$tmp/bad.json"

TWO_SERVICES='{"app":{"app":{"id":"web","source":{"kind":"image"},"services":[
  {"name":"api","image":"a/api:1","port":8080},{"name":"worker","image":"a/worker:1"}]}}}'

# ----------------------------------------------------------------- running

# run_case NAME OVERLAY [VAR=value ...]
# Runs the script once. VAR=value arguments are exported for the script on top
# of the defaults below ("VAR=" empties one). Afterwards: $status is the exit
# code, $out the step's output file, $outputs, $summary, $log the files.
run_case() {
  case_name="$1"
  local overlay="$2"
  shift 2
  dir="$tmp/case-$case_name"
  mkdir -p "$dir"
  out="$dir/out"
  outputs="$dir/outputs"
  summary="$dir/summary"
  log="$dir/log.json"
  : > "$out"

  printf '%s' "$overlay" > "$dir/overlay.json"
  jq -s '.[0] * .[1]' "$tmp/base.json" "$dir/overlay.json" > "$dir/scenario.json" ||
    { echo "bad overlay in $case_name"; exit 2; }

  python3 -I "$here/fake_caravana.py" "$dir/port" "$log" "$dir/scenario.json" &
  fake_pid=$!
  local i=0
  while [ ! -s "$dir/port" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
  [ -s "$dir/port" ] || { echo "the fake did not start"; exit 2; }
  local port
  port="$(cat "$dir/port")"

  # Sample every process command line while the script runs.
  : > "$dir/ps"
  (while [ ! -e "$dir/done" ]; do ps -axww -o args= >> "$dir/ps" 2> /dev/null; sleep 0.02; done) &
  sampler_pid=$!

  case_token="$TOKEN"
  case_gh_token=""
  local a
  for a in "$@"; do
    case "$a" in
      CARAVANA_TOKEN=*) case_token="${a#CARAVANA_TOKEN=}" ;;
      CARAVANA_GITHUB_TOKEN=*) case_gh_token="${a#CARAVANA_GITHUB_TOKEN=}" ;;
    esac
  done

  (
    for v in $(env | grep -E '^(GITHUB|CARAVANA)_' | cut -d= -f1); do unset "$v"; done
    export CARAVANA_URL="http://127.0.0.1:$port"
    export CARAVANA_TOKEN="$TOKEN"
    export CARAVANA_POLL_SECONDS=0.1
    export GITHUB_OUTPUT="$outputs"
    export GITHUB_STEP_SUMMARY="$summary"
    export GITHUB_SHA=0123456789abcdef0123456789abcdef01234567
    export GITHUB_REF=refs/heads/main
    export GITHUB_ACTOR=ana
    export GITHUB_SERVER_URL=https://github.com
    export GITHUB_REPOSITORY=acme/web
    export GITHUB_RUN_ID=212
    export GITHUB_API_URL="http://127.0.0.1:$port"
    [ "$#" -gt 0 ] && export "$@"
    exec "$script"
  ) > "$out" 2>&1
  status=$?

  touch "$dir/done"
  wait "$sampler_pid" 2> /dev/null
  sampler_pid=""
  kill "$fake_pid" 2> /dev/null
  wait "$fake_pid" 2> /dev/null
  fake_pid=""
  [ -f "$log" ] || echo '[]' > "$log"

  check_no_token_leak "$case_token"
  check_no_token_leak "$case_gh_token"
}

# A token may appear in the ::add-mask:: line (that is how the runner learns
# what to hide) and in the Authorization header the fake saw. Nowhere else.
check_no_token_leak() { # TOKEN
  local t="$1"
  [ -n "$t" ] || return 0
  if grep -v '^::add-mask::' "$out" | grep -qF -- "$t"; then
    fail "a token is in the step's output"
  else pass; fi
  if [ -f "$outputs" ] && grep -qF -- "$t" "$outputs"; then fail "a token is in the outputs file"; else pass; fi
  if [ -f "$summary" ] && grep -qF -- "$t" "$summary"; then fail "a token is in the job summary"; else pass; fi
  if jq -r '.[].path' "$log" | grep -qF -- "$t"; then fail "a token is in a request URL"; else pass; fi
  if jq -r '.[] | (.body, (.headers | del(.authorization) | tostring))' "$log" | grep -qF -- "$t"; then
    fail "a token is in a request body or another header"
  else pass; fi
  if grep -qF -- "$t" "$dir/ps"; then fail "a token is on a process command line"; else pass; fi
}

# ------------------------------------------------------------- assertions

exit_is() { # EXPECTED
  if [ "$status" = "$1" ]; then pass; else fail "exit code $status, wanted $1" "$(tail -n 5 "$out" | tr '\n' '|')"; fi
}
out_has() { # TEXT
  if grep -qF -- "$1" "$out"; then pass; else fail "output lacks: $1" "$(tail -n 6 "$out" | tr '\n' '|')"; fi
}
out_lacks() { # TEXT
  if grep -qF -- "$1" "$out"; then fail "output has: $1"; else pass; fi
}
outputs_has() { # name=value
  if [ -f "$outputs" ] && grep -qxF -- "$1" "$outputs"; then pass; else fail "outputs lack: $1" "$(tr '\n' '|' < "$outputs" 2> /dev/null)"; fi
}
outputs_lack() { # name
  if [ -f "$outputs" ] && grep -q "^$1=" "$outputs"; then fail "outputs have $1"; else pass; fi
}
summary_has() { # TEXT
  if [ -f "$summary" ] && grep -qF -- "$1" "$summary"; then pass; else fail "summary lacks: $1" "$(tr '\n' '|' < "$summary" 2> /dev/null)"; fi
}
eq() { # WHAT EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then pass; else fail "$1: wanted '$2', got '$3'"; fi
}

# count METHOD PATH-REGEX: how many such requests the fake saw.
count() {
  jq --arg m "$1" --arg p "$2" '[.[] | select(.method == $m and (.path | test($p)))] | length' "$log"
}
# req METHOD PATH-REGEX INDEX FILTER: a jq filter on one matching request
# (INDEX 0 is the first, -1 the last); empty string when there is none.
req() {
  jq -r --arg m "$1" --arg p "$2" --argjson i "$3" \
    "[.[] | select(.method == \$m and (.path | test(\$p)))] | .[\$i] // empty | $4" "$log"
}
requests_made() { jq 'length' "$log"; }
no_requests() { eq "requests made" 0 "$(requests_made)"; }

DEPLOYS='^/v1/apps/[^/]+/deployments$'

# The five origin headers a run from the default GitHub environment sends.
origin_sent() { # METHOD PATH-REGEX
  eq "origin commit" 0123456789abcdef0123456789abcdef01234567 "$(req "$1" "$2" -1 '.headers["caravana-origin-commit"]')"
  eq "origin ref" refs/heads/main "$(req "$1" "$2" -1 '.headers["caravana-origin-ref"]')"
  eq "origin actor" ana "$(req "$1" "$2" -1 '.headers["caravana-origin-actor"]')"
  eq "origin run" https://github.com/acme/web/actions/runs/212 "$(req "$1" "$2" -1 '.headers["caravana-origin-run"]')"
  eq "origin repository" acme/web "$(req "$1" "$2" -1 '.headers["caravana-origin-repository"]')"
}

# posted_body METHOD PATH-REGEX INDEX: the request body, normalised.
posted_json() { req "$1" "$2" "$3" '.body | fromjson' | jq -S -c .; }

# ================================================================= cases

echo "== deploying an image to a defined app"
run_case image-healthy '{"delay": 0.1}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 0
eq "first line is the mask" "::add-mask::$TOKEN" "$(head -n 1 "$out")"
eq "app reads" 1 "$(count GET '^/v1/apps/web$')"
eq "deploys" 1 "$(count POST "$DEPLOYS")"
eq "deployment reads (running, healthy)" 2 "$(count GET '^/v1/apps/web/deployments/dep1$')"
eq "If-Match is the revision" "\"$REV\"" "$(req POST "$DEPLOYS" 0 '.headers["if-match"]')"
eq "content type" application/json "$(req POST "$DEPLOYS" 0 '.headers["content-type"]')"
eq "token reached the server as a bearer token" "Bearer $TOKEN" "$(req POST "$DEPLOYS" 0 '.headers.authorization')"
eq "body: image replaced, rest kept" \
  "$(jq -S -c --arg i "$IMG" '.services[0].image = $i' <<< '{"id":"web","source":{"kind":"image"},"services":[{"name":"web","image":"x","port":8080,"env":{"A":"1"}}]}')" \
  "$(posted_json POST "$DEPLOYS" 0)"
origin_sent POST "$DEPLOYS"
outputs_has app-id=web
outputs_has mode=replace-image
summary_has '| Did | deployed a new image into the stored app |'
outputs_has deployment-id=dep1
outputs_has job-version=7
outputs_has status=healthy
outputs_lack promotion-id
out_has "Healthy: job version 7"
summary_has '| Status | `healthy` |'
summary_has '| Deployment | `dep1` |'
summary_has '| Nomad job version | `7` |'
summary_has "| Image | \`web: $IMG\` |"
summary_has '| Commit | `0123456789ab` |'
# The sampler must have seen curl running, or "not on a command line" proves nothing.
if grep -q 'curl --silent' "$dir/ps"; then pass; else fail "the process sampler never saw curl"; fi

echo "== no outputs file, no summary file"
run_case no-github-files '{}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG" GITHUB_OUTPUT= GITHUB_STEP_SUMMARY=
exit_is 0
if [ -e "$outputs" ] || [ -e "$summary" ]; then fail "files were written"; else pass; fi

echo "== the app ID"
id_case() { # NAME EXPECTED-ID VAR=value...
  local name="$1" want="$2"
  shift 2
  run_case "id-$name" '{}' CARAVANA_WAIT=false "$@"
  exit_is 0
  eq "app read path" 1 "$(count GET "^/v1/apps/$want\$")"
  outputs_has "app-id=$want"
}
id_case bare web CARAVANA_APP=web
id_case default-place web CARAVANA_PROJECT=default CARAVANA_ENVIRONMENT=production CARAVANA_NAME=web
id_case place labci--staging--web CARAVANA_PROJECT=labci CARAVANA_ENVIRONMENT=staging CARAVANA_NAME=web
id_case full labci--staging--web CARAVANA_APP=labci--staging--web
id_case default-staging default--staging--web CARAVANA_PROJECT=default CARAVANA_ENVIRONMENT=staging CARAVANA_NAME=web

echo "== inputs that are refused before any request"
bad_input() { # NAME TEXT VAR=value...
  local name="$1" text="$2"
  shift 2
  run_case "bad-$name" '{}' "$@"
  exit_is 1
  out_has "::error::"
  out_has "$text"
  no_requests
}
bad_input no-url "'url'" CARAVANA_URL= CARAVANA_APP=web
bad_input url-no-scheme "'url'" CARAVANA_URL=caravana.example.com CARAVANA_APP=web
bad_input no-token "'token'" CARAVANA_TOKEN= CARAVANA_APP=web
bad_input token-quote "'token'" 'CARAVANA_TOKEN=cvat_abc"def' CARAVANA_APP=web
bad_input token-space "'token'" 'CARAVANA_TOKEN=cvat_abc def' CARAVANA_APP=web
bad_input no-app "'project' is empty"
bad_input app-and-place "not both" CARAVANA_APP=web CARAVANA_PROJECT=shop
bad_input no-environment "'environment' is empty" CARAVANA_PROJECT=shop CARAVANA_NAME=web
bad_input no-name "'name' is empty" CARAVANA_PROJECT=shop CARAVANA_ENVIRONMENT=staging
bad_input app-uppercase "'app'" CARAVANA_APP=Web
bad_input app-two-parts "'app'" CARAVANA_APP=shop--web
bad_input app-four-parts "'app'" CARAVANA_APP=a--b--c--d
bad_input app-default-prod "bare name" CARAVANA_APP=default--production--web
bad_input name-double-dash "'name'" CARAVANA_PROJECT=shop CARAVANA_ENVIRONMENT=staging CARAVANA_NAME=we--b
bad_input project-uppercase "'project'" CARAVANA_PROJECT=Shop CARAVANA_ENVIRONMENT=staging CARAVANA_NAME=web
bad_input wait-value "'wait'" CARAVANA_APP=web CARAVANA_WAIT=maybe
bad_input timeout-word "'timeout'" CARAVANA_APP=web CARAVANA_TIMEOUT=soon
bad_input timeout-zero "'timeout'" CARAVANA_APP=web CARAVANA_TIMEOUT=0
bad_input fos-value "'fail-on-superseded'" CARAVANA_APP=web CARAVANA_FAIL_ON_SUPERSEDED=yes
bad_input promote-name "'promote'" CARAVANA_APP=web CARAVANA_PROMOTE=Prod
bad_input promote-no-wait "needs 'wait'" CARAVANA_APP=web CARAVANA_PROMOTE=production CARAVANA_WAIT=false
bad_input service-name "'service'" CARAVANA_APP=web CARAVANA_SERVICE=Bad_Name
bad_input definition-missing "'definition'" CARAVANA_APP=web "CARAVANA_DEFINITION=$tmp/nope.json"
bad_input definition-not-json "'definition'" CARAVANA_APP=web "CARAVANA_DEFINITION=$tmp/bad.json"

echo "== redeploy as stored"
run_case redeploy '{}' CARAVANA_APP=web
exit_is 0
eq "POST body is empty" "" "$(req POST "$DEPLOYS" 0 '.body')"
eq "no If-Match" "" "$(req POST "$DEPLOYS" 0 '.headers["if-match"] // ""')"
origin_sent POST "$DEPLOYS"
outputs_has status=healthy
outputs_has deployment-id=dep1
out_has "redeploying app 'web' as stored"
outputs_has mode=redeploy
summary_has '| Image | `web: ghcr.io/acme/web:latest@sha256:'

run_case redeploy-ignores-definition '{}' CARAVANA_APP=web "CARAVANA_DEFINITION=$tmp/def.json"
exit_is 0
eq "POST body is empty" "" "$(req POST "$DEPLOYS" 0 '.body')"
out_has "'definition' is ignored"

echo "== the image replaces the stored one, not the definition file"
run_case image-and-definition-defined '{}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG" "CARAVANA_DEFINITION=$tmp/def.json"
exit_is 0
eq "stored port kept" 8080 "$(req POST "$DEPLOYS" 0 '.body | fromjson | .services[0].port')"
eq "image set" "$IMG" "$(req POST "$DEPLOYS" 0 '.body | fromjson | .services[0].image')"
eq "If-Match sent" "\"$REV\"" "$(req POST "$DEPLOYS" 0 '.headers["if-match"]')"
out_has "'definition' is ignored"

echo "== define from a file"
run_case define-missing-app '{"app": null}' CARAVANA_APP=labci--staging--web "CARAVANA_DEFINITION=$tmp/def.json" "CARAVANA_IMAGE=$IMG"
exit_is 0
eq "deploys" 1 "$(count POST '^/v1/apps/labci--staging--web/deployments$')"
eq "no If-Match" "" "$(req POST "$DEPLOYS" 0 '.headers["if-match"] // ""')"
eq "file's app, image replaced" \
  "$(jq -S -c --arg i "$IMG" '.services[0].image = $i' "$tmp/def.json")" \
  "$(posted_json POST "$DEPLOYS" 0)"
origin_sent POST "$DEPLOYS"
outputs_has status=healthy
out_has "defining it from"
outputs_has mode=define
summary_has '| Did | defined the app from'

run_case define-without-image '{"app": null}' CARAVANA_APP=web "CARAVANA_DEFINITION=$tmp/def.json"
exit_is 0
eq "file as it is" "$(jq -S -c . "$tmp/def.json")" "$(posted_json POST "$DEPLOYS" 0)"

run_case define-undefined-app '{"app": {"defined": false, "app": {"id": "web", "source": {"kind": "image"}, "services": []}}}' \
  CARAVANA_APP=web "CARAVANA_DEFINITION=$tmp/def.json" "CARAVANA_IMAGE=$IMG"
exit_is 0
eq "deploys" 1 "$(count POST "$DEPLOYS")"
eq "image set" "$IMG" "$(req POST "$DEPLOYS" 0 '.body | fromjson | .services[0].image')"
eq "no If-Match" "" "$(req POST "$DEPLOYS" 0 '.headers["if-match"] // ""')"

echo "== no definition anywhere"
NODEF="has no definition: give 'definition' (or 'image' with a definition file)"
run_case nodef-missing-image '{"app": null}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "::error::App 'web' $NODEF"
eq "no deploy" 0 "$(count POST "$DEPLOYS")"
run_case nodef-missing-plain '{"app": null}' CARAVANA_APP=web
exit_is 1
out_has "$NODEF"
eq "no deploy" 0 "$(count POST "$DEPLOYS")"
run_case nodef-undefined-image '{"app": {"defined": false, "app": {"id": "web", "source": {"kind": "image"}, "services": []}}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "$NODEF"
eq "no deploy" 0 "$(count POST "$DEPLOYS")"
run_case nodef-undefined-plain '{"app": {"defined": false, "app": {"id": "web", "source": {"kind": "image"}, "services": []}}}' CARAVANA_APP=web
exit_is 1
out_has "$NODEF"
eq "no deploy" 0 "$(count POST "$DEPLOYS")"

echo "== services"
run_case multi-no-service "$TWO_SERVICES" CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "::error::App 'web' has 2 services (api, worker): give the input 'service'"
eq "no deploy" 0 "$(count POST "$DEPLOYS")"
run_case multi-service "$TWO_SERVICES" CARAVANA_APP=web "CARAVANA_IMAGE=$IMG" CARAVANA_SERVICE=worker
exit_is 0
eq "worker image set" "$IMG" "$(req POST "$DEPLOYS" 0 '.body | fromjson | .services[1].image')"
eq "api image kept" a/api:1 "$(req POST "$DEPLOYS" 0 '.body | fromjson | .services[0].image')"
eq "api port kept" 8080 "$(req POST "$DEPLOYS" 0 '.body | fromjson | .services[0].port')"
run_case multi-service-unknown "$TWO_SERVICES" CARAVANA_APP=web "CARAVANA_IMAGE=$IMG" CARAVANA_SERVICE=nope
exit_is 1
out_has "The input 'service' ('nope') is not a service of app 'web' (it has: api, worker)."
eq "no deploy" 0 "$(count POST "$DEPLOYS")"
run_case single-service-named '{}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG" CARAVANA_SERVICE=web
exit_is 0
eq "image set" "$IMG" "$(req POST "$DEPLOYS" 0 '.body | fromjson | .services[0].image')"
run_case define-multi-no-service '{"app": null}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG" "CARAVANA_DEFINITION=$tmp/def2.json"
exit_is 1
out_has "give the input 'service'"
eq "no deploy" 0 "$(count POST "$DEPLOYS")"
run_case define-multi-service '{"app": null}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG" "CARAVANA_DEFINITION=$tmp/def2.json" CARAVANA_SERVICE=web
exit_is 0
eq "web image set" "$IMG" "$(req POST "$DEPLOYS" 0 '.body | fromjson | .services[0].image')"
eq "worker kept" a/worker:1 "$(req POST "$DEPLOYS" 0 '.body | fromjson | .services[1].image')"

echo "== the app changed under us (412)"
run_case stale-once '{"deploy": {"stale_once": 1}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 0
eq "app read twice" 2 "$(count GET '^/v1/apps/web$')"
eq "deploy sent twice" 2 "$(count POST "$DEPLOYS")"
eq "first If-Match" "\"$REV\"" "$(req POST "$DEPLOYS" 0 '.headers["if-match"]')"
eq "second If-Match is the new revision" "\"fedcba9876543210\"" "$(req POST "$DEPLOYS" 1 '.headers["if-match"]')"
out_has "reading it again and retrying once"
outputs_has status=healthy
run_case stale-always '{"deploy": {"always_stale": true}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
eq "deploy sent twice, no more" 2 "$(count POST "$DEPLOYS")"
out_has "::error::Caravana answered 412 deploying app 'web': app_changed:"

echo "== how a deploy ends"
run_case failed '{"deploy": {"final": "failed", "error": "health check never passed"}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "::error::The deploy ended 'failed': health check never passed"
outputs_has status=failed
outputs_has deployment-id=dep1
outputs_has job-version=7
summary_has '| Status | `failed` |'
summary_has "The deploy ended \`failed\`: health check never passed"
run_case reverted '{"deploy": {"final": "reverted", "error": "rolled back to version 6"}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "::error::The deploy ended 'reverted': rolled back to version 6"
outputs_has status=reverted
run_case superseded '{"deploy": {"final": "superseded", "error": "a newer deploy replaced it"}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 0
out_has "::notice::The deployment dep1 was superseded"
outputs_has status=superseded
summary_has '| Status | `superseded` |'
run_case superseded-fail '{"deploy": {"final": "superseded", "error": "a newer deploy replaced it"}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG" CARAVANA_FAIL_ON_SUPERSEDED=true
exit_is 1
out_has "::error::The deployment dep1 was superseded by a newer deploy: a newer deploy replaced it"
outputs_has status=superseded
run_case superseded-at-once '{"deploy": {"initial": "superseded", "final": "superseded"}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 0
eq "no polling needed" 0 "$(count GET '/deployments/dep1$')"
outputs_has status=superseded
run_case warnings '{"deploy": {"warnings": [{"field": "services[0].secrets", "message": "secret DB_PASS is deleted\nbye"}, {"field": "", "message": "plain note"}]}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 0
out_has "::warning::services[0].secrets: secret DB_PASS is deleted bye"
out_has "::warning::plain note"
run_case warnings-on-failure '{"deploy": {"final": "failed", "error": "boom", "warnings": [{"field": "x", "message": "careful"}]}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "::warning::x: careful"
run_case timeout '{"deploy": {"final": "never"}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG" CARAVANA_TIMEOUT=1
exit_is 1
out_has "::error::The deployment dep1 was still 'running' after 1 seconds; giving up waiting. Caravana goes on with it."
outputs_has status=running
outputs_has deployment-id=dep1
summary_has "still \`running\` after 1 seconds"
run_case wait-false '{}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG" CARAVANA_WAIT=false
exit_is 0
out_has "Deployment started: dep1"
eq "no polling" 0 "$(count GET '/deployments/dep1$')"
outputs_has deployment-id=dep1
outputs_has status=pending
outputs_has job-version=
summary_has '(not waited for)'
run_case transient-503 '{"deploy": {"transient_503": 2}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 0
out_has "::warning::Caravana answered 503 reading the deployment; trying again."
outputs_has status=healthy
run_case absolute-location '{"deploy": {"absolute_location": true}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 0
eq "polled" 2 "$(count GET '^/v1/apps/web/deployments/dep1$')"

echo "== Caravana says no"
run_case wrong-token '{"token": "cvat_somethingelse"}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "::error::Caravana answered 401 reading app 'web': check the input 'token'"
eq "stopped at the first request" 1 "$(requests_made)"
run_case scope '{"forbid": true}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "Caravana answered 403 reading app 'web': token_scope: this token can only deploy app web of project shop."
out_has "Check the input 'token'"
eq "stopped at the first request" 1 "$(requests_made)"
run_case unreachable '{}' CARAVANA_URL=http://127.0.0.1:1 CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "::error::Could not reach http://127.0.0.1:1: check the input 'url'"
run_case plain-http-warning '{}' CARAVANA_URL=http://caravana.invalid:1 CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "::warning::The input 'url' is plain http"
run_case stopped '{"app": {"stoppedAt": "2026-10-18T09:00:00Z"}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "::error::The app is stopped: start it first"
eq "no deploy" 0 "$(count POST "$DEPLOYS")"
run_case stopped-409 '{"deploy": {"post_error": {"status": 409, "error": {"code": "app_stopped", "message": "app web is stopped"}}}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "::error::The app is stopped: start it first (Caravana said app_stopped: app web is stopped)"
run_case image-not-found '{"deploy": {"post_error": {"status": 422, "error": {"code": "image_not_found", "message": "no such tag", "field": "services[0].image"}}}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "::error::Caravana answered 422 deploying app 'web': image_not_found: no such tag (services[0].image)"
run_case server-error '{"deploy": {"post_error": {"status": 500, "raw": "kaboom from a proxy"}}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "Caravana answered 500 deploying app 'web': kaboom from a proxy"
run_case deploy-403 '{"deploy": {"post_error": {"status": 403, "error": {"code": "token_scope", "message": "out of scope"}}}}' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "token_scope: out of scope"
out_has "Check the input 'token'"

echo "== promote"
PROMO_ENV=(CARAVANA_APP=shop--staging--web "CARAVANA_IMAGE=$IMG" CARAVANA_PROMOTE=production)
SHOP_APP='{"app": {"app": {"id": "shop--staging--web", "source": {"kind": "image"}, "services": [{"name": "web", "image": "a/web:1"}]}}}'
run_case promote-healthy "$(jq -c -s '.[0] * {"delay": 0.1}' <<< "$SHOP_APP")" "${PROMO_ENV[@]}"
exit_is 0
eq "promote requests" 1 "$(count POST '^/v1/apps/shop--staging--web/promote$')"
eq "promote body" '{"to":"production"}' "$(posted_json POST '/promote$' 0)"
eq "promote content type" application/json "$(req POST '/promote$' 0 '.headers["content-type"]')"
eq "promote has no If-Match" "" "$(req POST '/promote$' 0 '.headers["if-match"] // ""')"
origin_sent POST '/promote$'
eq "promotion polled on the target" 2 "$(count GET '^/v1/apps/shop--production--web/deployments/prom1$')"
eq "promote came after the deploy was healthy" 2 "$(count GET '^/v1/apps/shop--staging--web/deployments/dep1$')"
outputs_has app-id=shop--staging--web
outputs_has deployment-id=dep1
outputs_has status=healthy
outputs_has promotion-id=prom1
outputs_has promotion-status=healthy
out_has "Promotion healthy: job version 7"
summary_has '| Promotion to production | `healthy` |'
summary_has '| Promotion deployment | `prom1` |'
summary_has '| Promoted app | `shop--production--web` |'
echo "== promote only (no image, no definition: nothing is deployed first)"
ONLY_ENV=(CARAVANA_APP=shop--staging--web CARAVANA_PROMOTE=production)
run_case promote-only "$SHOP_APP" "${ONLY_ENV[@]}"
exit_is 0
eq "no deploy request" 0 "$(count POST '/deployments$')"
eq "the app was read" 1 "$(count GET '^/v1/apps/shop--staging--web$')"
eq "no source deployment read" 0 "$(count GET '^/v1/apps/shop--staging--web/deployments/')"
eq "promoted" 1 "$(count POST '^/v1/apps/shop--staging--web/promote$')"
eq "promote body" '{"to":"production"}' "$(posted_json POST '/promote$' 0)"
origin_sent POST '/promote$'
eq "promotion polled until healthy" 2 "$(count GET '^/v1/apps/shop--production--web/deployments/prom1$')"
outputs_has app-id=shop--staging--web
outputs_has mode=promote-only
summary_has '| Did | promoted only, without deploying first |'
outputs_has promotion-id=prom1
outputs_has promotion-status=healthy
outputs_lack deployment-id
outputs_lack status
outputs_lack job-version
out_has "Promotion healthy: job version 7"
summary_has "Promoted the newest healthy deployment of shop--staging--web to production."
summary_has '| Promotion to production | `healthy` |'
run_case promote-only-bare '{}' CARAVANA_APP=web CARAVANA_PROMOTE=production
exit_is 0
eq "no deploy request" 0 "$(count POST '/deployments$')"
eq "promoted" 1 "$(count POST '^/v1/apps/web/promote$')"
promote_only_refused() { # NAME STATUS CODE MESSAGE
  run_case "promote-only-$1" "{\"promote\": {\"post_error\": {\"status\": $2, \"error\": {\"code\": \"$3\", \"message\": \"$4\"}}}}" "${ONLY_ENV[@]}"
  exit_is 1
  eq "no deploy request" 0 "$(count POST '/deployments$')"
  out_has "::error::Caravana answered $2 promoting app 'shop--staging--web' to 'production': $3: $4"
  outputs_lack promotion-id
  outputs_lack status
}
promote_only_refused not-healthy 409 deployment_not_healthy "the newest deployment is failed"
promote_only_refused no-definition 409 definition_not_recorded "the deployment has no recorded definition"
promote_only_refused not-in-env 404 app_not_in_environment "no app web in environment production"
run_case promote-only-failed '{"promote": {"final": "failed", "error": "target unhealthy"}}' "${ONLY_ENV[@]}"
exit_is 1
eq "no deploy request" 0 "$(count POST '/deployments$')"
out_has "::error::The promotion ended 'failed': target unhealthy"
outputs_has promotion-status=failed
run_case promote-only-timeout '{"promote": {"final": "never"}}' "${ONLY_ENV[@]}" CARAVANA_TIMEOUT=1
exit_is 1
out_has "The promotion prom1 was still 'running' after 1 seconds"
outputs_has promotion-status=running
run_case promote-only-superseded '{"promote": {"final": "superseded", "error": "replaced"}}' "${ONLY_ENV[@]}"
exit_is 0
outputs_has promotion-status=superseded
run_case promote-only-stopped '{"app": {"stoppedAt": "2026-10-18T09:00:00Z"}}' "${ONLY_ENV[@]}"
exit_is 1
out_has "::error::The app is stopped: start it first"
eq "no promote request" 0 "$(count POST '/promote$')"
run_case promote-only-no-app '{"app": null}' "${ONLY_ENV[@]}"
exit_is 1
out_has "::error::App 'shop--staging--web' does not exist: there is nothing to promote."
eq "no promote request" 0 "$(count POST '/promote$')"
run_case promote-only-401 '{"token": "cvat_other"}' "${ONLY_ENV[@]}"
exit_is 1
out_has "check the input 'token'"
run_case promote-definition-deploys-first '{}' "${ONLY_ENV[@]}" "CARAVANA_DEFINITION=$tmp/def.json"
exit_is 0
eq "a definition means a deploy first" 1 "$(count POST '/deployments$')"
eq "then promoted" 1 "$(count POST '/promote$')"
run_case promote-after-failed '{"deploy": {"final": "failed", "error": "nope"}}' "${PROMO_ENV[@]}"
exit_is 1
eq "no promote request" 0 "$(count POST '/promote$')"
outputs_lack promotion-id
run_case promote-refused '{"promote": {"post_error": {"status": 409, "error": {"code": "promotion_removes_service", "message": "the target has a service the source lacks", "field": "services.db"}}}}' "${PROMO_ENV[@]}"
exit_is 1
out_has "::error::Caravana answered 409 promoting app 'shop--staging--web' to 'production': promotion_removes_service: the target has a service the source lacks (services.db)"
outputs_has status=healthy
outputs_lack promotion-id
summary_has "Promoting to \`production\` was refused (409)"
run_case promote-failed '{"promote": {"final": "failed", "error": "target unhealthy"}}' "${PROMO_ENV[@]}"
exit_is 1
out_has "::error::The promotion ended 'failed': target unhealthy"
outputs_has promotion-id=prom1
outputs_has promotion-status=failed
outputs_has status=healthy
summary_has "The promotion to \`production\` ended \`failed\`: target unhealthy"
run_case promote-timeout '{"promote": {"final": "never"}}' "${PROMO_ENV[@]}" CARAVANA_TIMEOUT=1
exit_is 1
out_has "The promotion prom1 was still 'running' after 1 seconds"
outputs_has promotion-status=running
run_case promote-superseded '{"promote": {"final": "superseded", "error": "replaced"}}' "${PROMO_ENV[@]}"
exit_is 0
outputs_has promotion-status=superseded
out_has "::notice::The promotion prom1 was superseded"
run_case promote-superseded-fail '{"promote": {"final": "superseded", "error": "replaced"}}' "${PROMO_ENV[@]}" CARAVANA_FAIL_ON_SUPERSEDED=true
exit_is 1
run_case promote-after-superseded '{"deploy": {"final": "superseded", "error": "replaced"}}' "${PROMO_ENV[@]}"
exit_is 0
eq "no promote request" 0 "$(count POST '/promote$')"
out_has "::warning::Not promoting to 'production': this deployment was superseded."
run_case promote-403 '{"promote": {"post_error": {"status": 403, "error": {"code": "token_scope", "message": "out of scope"}}}}' "${PROMO_ENV[@]}"
exit_is 1
out_has "Check the input 'token'"

echo "== origin headers"
no_origin() { # METHOD PATH-REGEX HEADER
  eq "no $3" "" "$(req "$1" "$2" 0 ".headers[\"$3\"] // \"\"")"
}
run_case origin-none '{}' CARAVANA_APP=web GITHUB_SHA= GITHUB_REF= GITHUB_ACTOR= GITHUB_SERVER_URL= GITHUB_REPOSITORY= GITHUB_RUN_ID=
exit_is 0
for h in commit ref actor run repository; do no_origin POST "$DEPLOYS" "caravana-origin-$h"; done
run_case origin-bad-sha '{}' CARAVANA_APP=web GITHUB_SHA=xyz
exit_is 0
no_origin POST "$DEPLOYS" caravana-origin-commit
eq "ref still sent" refs/heads/main "$(req POST "$DEPLOYS" 0 '.headers["caravana-origin-ref"]')"
run_case origin-short-sha '{}' CARAVANA_APP=web GITHUB_SHA=abc1234
exit_is 0
eq "7 hex digits is enough" abc1234 "$(req POST "$DEPLOYS" 0 '.headers["caravana-origin-commit"]')"
run_case origin-long-ref '{}' CARAVANA_APP=web "GITHUB_REF=$(printf 'a%.0s' $(seq 1 300))"
exit_is 0
eq "ref cut to 255" 255 "$(req POST "$DEPLOYS" 0 '.headers["caravana-origin-ref"] | length')"
run_case origin-unprintable '{}' CARAVANA_APP=web "GITHUB_REF=$(printf 'x\ty')"
exit_is 0
eq "tab removed" xy "$(req POST "$DEPLOYS" 0 '.headers["caravana-origin-ref"]')"
run_case origin-http-server '{}' CARAVANA_APP=web GITHUB_SERVER_URL=http://ghe.local
exit_is 0
no_origin POST "$DEPLOYS" caravana-origin-run
run_case origin-no-run-id '{}' CARAVANA_APP=web GITHUB_RUN_ID=
exit_is 0
no_origin POST "$DEPLOYS" caravana-origin-run
eq "commit still sent" 0123456789abcdef0123456789abcdef01234567 "$(req POST "$DEPLOYS" 0 '.headers["caravana-origin-commit"]')"
run_case origin-ghes '{}' CARAVANA_APP=web GITHUB_SERVER_URL=https://git.example.com/ GITHUB_RUN_ID=9
exit_is 0
eq "run URL from the server URL" https://git.example.com/acme/web/actions/runs/9 "$(req POST "$DEPLOYS" 0 '.headers["caravana-origin-run"]')"
run_case origin-pr-not-preview '{}' CARAVANA_APP=web GITHUB_REF=refs/pull/12/merge GITHUB_HEAD_REF=feature/x
exit_is 0
eq "outside preview mode the ref is GITHUB_REF" refs/pull/12/merge "$(req POST "$DEPLOYS" 0 '.headers["caravana-origin-ref"]')"

echo "== preview mode"
GHTOKEN="ghs_TESTGITHUBTOKEN0123456789abcdefghij"
SECRET1="s3cr3t-Pw-0001"
SECRET2="zz-unused-9"

# event FILE ACTION NUMBER FORK: a pull_request event file.
event() {
  jq -nc --arg a "$2" --argjson n "$3" --argjson f "$4" \
    '{action: $a, number: $n, pull_request: {number: $n, head: {repo: {fork: $f}}}}' > "$1"
}
event "$tmp/ev-opened.json" opened 12 false
event "$tmp/ev-sync.json" synchronize 12 false
event "$tmp/ev-closed.json" closed 12 false
event "$tmp/ev-labeled.json" labeled 12 false
event "$tmp/ev-fork.json" opened 12 true
echo '{"zen": "no number here"}' > "$tmp/ev-nonumber.json"

# ov JSON...: scenario overlays merged, later ones winning.
ov() { printf '%s\n' "$@" | jq -c -s 'reduce .[] as $o ({}; . * $o)'; }

GH="{\"gh_token\": \"$GHTOKEN\"}"
SRC='{"apps": {"shop--staging--web": {"defined": true, "revision": "aaaa111122223333", "app": {
  "id": "shop--staging--web", "source": {"kind": "image"}, "services": [
    {"name": "web", "image": "ghcr.io/acme/web:staging", "env": {"A": "1"},
     "ports": [{"name": "http", "containerPort": 8080, "published": 3478}],
     "domains": [{"host": "staging.example.com", "port": "http", "teamOnly": true}],
     "backup": {"engine": "postgres"},
     "secrets": [{"name": "DB_PASS"}, {"name": "VAULT", "from": {"provider": "bella", "path": "p/x"}}]},
    {"name": "worker", "image": "ghcr.io/acme/worker:staging",
     "domains": [{"host": "w.example.com", "port": "x"}], "backup": {"engine": "volume"}}]}}}}'
PREVIEW_APP='{"apps": {"shop--pr-12--web": {"defined": true, "revision": "bbbb111122223333", "app": {
  "id": "shop--pr-12--web", "source": {"kind": "image"}, "services": [
    {"name": "web", "image": "ghcr.io/acme/web:old", "ports": [{"name": "http", "containerPort": 8080}],
     "domains": [{"host": "pr-12-web.example.com", "port": "http", "teamOnly": true}],
     "secrets": [{"name": "DB_PASS"}]},
    {"name": "worker", "image": "ghcr.io/acme/worker:staging"}]}}}}'
MARKER='<!-- caravana-preview:shop--pr-12--web -->'
OLD_COMMENT="{\"comments\": [{\"id\": 5, \"body\": \"someone else\"}, {\"id\": 77, \"body\": \"$MARKER\\nold\"}]}"

PV=(CARAVANA_PREVIEW=true CARAVANA_PROJECT=shop CARAVANA_NAME=web "CARAVANA_IMAGE=$IMG" CARAVANA_SERVICE=web
  'CARAVANA_PREVIEW_DOMAIN=pr-{pr}-web.example.com'
  "CARAVANA_PREVIEW_SECRETS=DB_PASS=$SECRET1"$'\n'"EXTRA=$SECRET2"
  "CARAVANA_GITHUB_TOKEN=$GHTOKEN" GITHUB_EVENT_NAME=pull_request "GITHUB_EVENT_PATH=$tmp/ev-opened.json")

# value_hidden VALUE: a preview secret's value is in the deploy body (it has to
# be) and nowhere else: not the output, outputs, summary, comments, a process
# command line or a request path.
value_hidden() {
  if grep -v '^::add-mask::' "$out" | grep -qF -- "$1"; then fail "a secret value is in the step's output"; else pass; fi
  if [ -f "$outputs" ] && grep -qF -- "$1" "$outputs"; then fail "a secret value is in the outputs file"; else pass; fi
  if [ -f "$summary" ] && grep -qF -- "$1" "$summary"; then fail "a secret value is in the job summary"; else pass; fi
  if jq -r '.[] | select(.path | startswith("/repos/")) | .body' "$log" | grep -qF -- "$1"; then fail "a secret value is in a comment"; else pass; fi
  if jq -r '.[].path' "$log" | grep -qF -- "$1"; then fail "a secret value is in a request URL"; else pass; fi
  if grep -qF -- "$1" "$dir/ps"; then fail "a secret value is on a process command line"; else pass; fi
}
comment_body() { req "$1" "$2" "$3" '.body | fromjson | .body'; }
COMMENTS='^/repos/acme/web/issues/12/comments'
ONE_COMMENT='^/repos/acme/web/issues/comments/77$'
ENVS='^/v1/projects/shop/environments$'
PREVIEW_DEPLOYS='^/v1/apps/shop--pr-12--web/deployments$'

echo "-- opened: a new preview from staging"
run_case preview-opened "$(ov "$GH" "$SRC")" "${PV[@]}"
exit_is 0
eq "first line is the mask" "::add-mask::$TOKEN" "$(head -n 1 "$out")"
out_has "::add-mask::$GHTOKEN"
out_has "::add-mask::$SECRET1"
eq "the source app was read" 1 "$(count GET '^/v1/apps/shop--staging--web$')"
eq "the preview app was read" 1 "$(count GET '^/v1/apps/shop--pr-12--web$')"
eq "environment created" 1 "$(count POST "$ENVS")"
eq "environment body" '{"name":"pr-12"}' "$(posted_json POST "$ENVS" 0)"
eq "environment content type" application/json "$(req POST "$ENVS" 0 '.headers["content-type"]')"
eq "the first change is the environment" "/v1/projects/shop/environments" "$(jq -r '[.[] | select(.method == "POST")][0].path' "$log")"
eq "one deploy, into the preview" 1 "$(count POST "$PREVIEW_DEPLOYS")"
eq "no If-Match (the app is defined, not replaced)" "" "$(req POST "$PREVIEW_DEPLOYS" 0 '.headers["if-match"] // ""')"
eq "the definition: image, domain, no backup, no published, secret from the input" \
  "$(jq -S -c --arg i "$IMG" --arg p "$SECRET1" '{id: "shop--pr-12--web", source: {kind: "image"}, services: [
      {name: "web", image: $i, env: {A: "1"}, ports: [{name: "http", containerPort: 8080}],
       domains: [{host: "pr-12-web.example.com", port: "http"}],
       secrets: [{name: "DB_PASS", value: $p}, {name: "VAULT", from: {provider: "bella", path: "p/x"}}]},
      {name: "worker", image: "ghcr.io/acme/worker:staging"}]}' <<< null)" \
  "$(posted_json POST "$PREVIEW_DEPLOYS" 0)"
origin_sent POST "$PREVIEW_DEPLOYS"
out_has "::warning::The input 'preview-secrets' has EXTRA"
outputs_has app-id=shop--pr-12--web
outputs_has mode=preview
outputs_has preview-environment=pr-12
outputs_has preview-url=https://pr-12-web.example.com
outputs_has status=healthy
summary_has '| Preview address | https://pr-12-web.example.com |'
summary_has "| Did | opened preview \`pr-12\` from \`staging\` and deployed it |"
eq "comments listed" 1 "$(count GET "$COMMENTS")"
eq "comment created" 1 "$(count POST "$COMMENTS")"
eq "the comment is written with the GitHub token" "Bearer $GHTOKEN" "$(req POST "$COMMENTS" 0 '.headers.authorization')"
c="$(comment_body POST "$COMMENTS" 0)"
case "$c" in "$MARKER"*) pass ;; *) fail "the comment starts with the marker" "$c" ;; esac
case "$c" in *'[https://pr-12-web.example.com](https://pr-12-web.example.com)'*) pass ;; *) fail "the comment has the address as a link" "$c" ;; esac
case "$c" in *'`healthy`'*) pass ;; *) fail "the comment has the status" "$c" ;; esac
case "$c" in *'`0123456789ab`'*) pass ;; *) fail "the comment has the 12-character commit" "$c" ;; esac
case "$c" in *'sign in as `team` with your project'*) pass ;; *) fail "the comment mentions the team password" "$c" ;; esac
value_hidden "$SECRET1"
value_hidden "$SECRET2"

run_case preview-head-ref "$(ov "$GH" "$SRC")" "${PV[@]}" GITHUB_REF=refs/pull/12/merge GITHUB_HEAD_REF=feature/checkout-v2
exit_is 0
eq "the preview's ref is the pull request's branch" refs/heads/feature/checkout-v2 "$(req POST "$PREVIEW_DEPLOYS" 0 '.headers["caravana-origin-ref"]')"
run_case preview-long-head-ref "$(ov "$GH" "$SRC")" "${PV[@]}" "GITHUB_HEAD_REF=$(printf 'b%.0s' $(seq 1 300))"
exit_is 0
eq "the branch ref is cut to 255" 255 "$(req POST "$PREVIEW_DEPLOYS" 0 '.headers["caravana-origin-ref"] | length')"

echo "-- synchronize: the image replaces the stored one, the comment is edited"
run_case preview-sync "$(ov "$GH" "$PREVIEW_APP" "$OLD_COMMENT" '{"environments": {"existing": ["pr-12"]}}')" \
  "${PV[@]}" "GITHUB_EVENT_PATH=$tmp/ev-sync.json"
exit_is 0
eq "the source app was not read" 0 "$(count GET '^/v1/apps/shop--staging--web$')"
eq "environment already there is fine" 1 "$(count POST "$ENVS")"
out_has "already exists"
eq "one deploy" 1 "$(count POST "$PREVIEW_DEPLOYS")"
eq "If-Match is the revision" '"bbbb111122223333"' "$(req POST "$PREVIEW_DEPLOYS" 0 '.headers["if-match"]')"
eq "image replaced, the rest (domain with Team only, secret name) kept" \
  "$(jq -S -c --arg i "$IMG" '.services[0].image = $i' <<< "$(jq -c '.apps["shop--pr-12--web"].app' <<< "$PREVIEW_APP")")" \
  "$(posted_json POST "$PREVIEW_DEPLOYS" 0)"
eq "no new comment" 0 "$(count POST "$COMMENTS")"
eq "the comment is edited" 1 "$(count PATCH "$ONE_COMMENT")"
c="$(comment_body PATCH "$ONE_COMMENT" 0)"
case "$c" in "$MARKER"*'`healthy`'*) pass ;; *) fail "the edited comment has the marker and the status" "$c" ;; esac
outputs_has mode=preview
outputs_has preview-url=https://pr-12-web.example.com
summary_has "| Did | deployed the pull request's image into preview \`pr-12\` |"
value_hidden "$SECRET1"

run_case preview-sync-new-domain "$(ov "$GH" "$PREVIEW_APP" "$OLD_COMMENT")" \
  "${PV[@]}" "GITHUB_EVENT_PATH=$tmp/ev-sync.json" 'CARAVANA_PREVIEW_DOMAIN=new-{pr}.example.com'
exit_is 0
eq "the domain is rewritten, the other service has none" \
  '[{"host":"new-12.example.com","port":"http"}]|null' \
  "$(req POST "$PREVIEW_DEPLOYS" 0 '.body | fromjson | ([.services[0].domains] | tostring) + "|" + (.services[1].domains | tostring)' | sed 's/^\[\(.*\)\]|/\1|/')"
outputs_has preview-url=https://new-12.example.com

echo "-- opened with no preview domain: no address at all"
run_case preview-no-domain "$(ov "$GH" "$SRC")" "${PV[@]}" CARAVANA_PREVIEW_DOMAIN=
exit_is 0
eq "no service has a domain" 0 "$(req POST "$PREVIEW_DEPLOYS" 0 '[.body | fromjson | .services[] | select(.domains)] | length')"
eq "backup is gone from every service" 0 "$(req POST "$PREVIEW_DEPLOYS" 0 '[.body | fromjson | .services[] | select(.backup)] | length')"
outputs_has preview-url=
c="$(comment_body POST "$COMMENTS" 0)"
case "$c" in *'none (the preview has no domain)'*) pass ;; *) fail "the comment says there is no address" "$c" ;; esac
case "$c" in *'sign in as'*) fail "the comment mentions a password without a domain" ;; *) pass ;; esac

echo "-- a comment found on a later page is the one edited"
PAGES="{\"comments_page\": 1, \"comments\": [{\"id\": 1, \"body\": \"a\"}, {\"id\": 2, \"body\": \"b\"}, {\"id\": 77, \"body\": \"$MARKER\"}]}"
run_case preview-comment-pages "$(ov "$GH" "$SRC" "$PAGES")" "${PV[@]}"
exit_is 0
eq "three pages read" 3 "$(count GET "$COMMENTS")"
eq "the third comment is edited" 1 "$(count PATCH "$ONE_COMMENT")"
eq "none created" 0 "$(count POST "$COMMENTS")"

echo "-- a deploy that fails says so in the comment, and fails the step"
run_case preview-failed "$(ov "$GH" "$SRC" '{"deploy": {"final": "failed", "error": "health check never passed"}}')" "${PV[@]}"
exit_is 1
out_has "::error::The deploy ended 'failed': health check never passed"
outputs_has status=failed
c="$(comment_body POST "$COMMENTS" 0)"
case "$c" in *'`failed`'*) pass ;; *) fail "the comment says failed" "$c" ;; esac

echo "-- no GitHub token: no comment, a notice"
run_case preview-no-gh-token "$SRC" "${PV[@]}" CARAVANA_GITHUB_TOKEN=
exit_is 0
out_has "::notice::The input 'github-token' is empty"
eq "no GitHub request" 0 "$(count GET '^/repos/')"
eq "deployed anyway" 1 "$(count POST "$PREVIEW_DEPLOYS")"

echo "-- GitHub refuses the comment: a warning, not a failure"
run_case preview-comment-refused "$(ov "$GH" "$SRC" '{"gh_fail": 403}')" "${PV[@]}"
exit_is 0
out_has "::warning::The pull request comment was refused (HTTP 403"
outputs_has status=healthy

echo "-- closed: the app, then the environment, then the comment"
run_case preview-closed "$(ov "$GH" "$OLD_COMMENT")" "${PV[@]}" CARAVANA_IMAGE= CARAVANA_PREVIEW_SECRETS= "GITHUB_EVENT_PATH=$tmp/ev-closed.json"
exit_is 0
eq "no app read" 0 "$(count GET '^/v1/apps/')"
eq "app deleted" 1 "$(count DELETE '^/v1/apps/shop--pr-12--web$')"
eq "environment deleted" 1 "$(count DELETE '^/v1/projects/shop/environments/pr-12$')"
eq "app before environment" "/v1/apps/shop--pr-12--web" "$(jq -r '[.[] | select(.method == "DELETE")][0].path' "$log")"
eq "no deploy" 0 "$(count POST '/deployments$')"
eq "comment edited" 1 "$(count PATCH "$ONE_COMMENT")"
eq "comment text" "$(printf '%s\nPreview closed and removed.' "$MARKER")" "$(comment_body PATCH "$ONE_COMMENT" 0)"
eq "no comment created" 0 "$(count POST "$COMMENTS")"
outputs_has mode=preview-closed
outputs_has preview-environment=pr-12
outputs_has app-id=shop--pr-12--web
run_case preview-closed-gone "$(ov "$GH" '{"delete_app": {"status": 404}, "delete_env": {"status": 404}}')" "${PV[@]}" CARAVANA_IMAGE= "GITHUB_EVENT_PATH=$tmp/ev-closed.json"
exit_is 0
out_has "was already gone"
eq "no comment to edit, none created" 0 "$(count POST "$COMMENTS")"
eq "no comment edited" 0 "$(count PATCH '^/repos/')"
run_case preview-closed-not-empty "$(ov "$GH" "$OLD_COMMENT" '{"delete_env": {"status": 409}}')" "${PV[@]}" CARAVANA_IMAGE= "GITHUB_EVENT_PATH=$tmp/ev-closed.json"
exit_is 0
out_has "::notice::Environment 'pr-12' stays: another app of project 'shop' still has a preview there."
eq "comment edited all the same" 1 "$(count PATCH "$ONE_COMMENT")"
run_case preview-closed-refused "$(ov "$GH" '{"delete_app": {"status": 403}}')" "${PV[@]}" CARAVANA_IMAGE= "GITHUB_EVENT_PATH=$tmp/ev-closed.json"
exit_is 1
out_has "::error::Caravana answered 403 deleting preview app 'shop--pr-12--web'"
eq "environment not deleted" 0 "$(count DELETE '/environments/')"

echo "-- the preview limit"
run_case preview-limit "$(ov "$GH" "$SRC" '{"environments": {"limit": true}}')" "${PV[@]}"
exit_is 1
out_has "::error::Caravana answered 409 opening preview environment 'pr-12': preview_limit: project shop has 5 open previews (pr-3, pr-4, pr-7, pr-9, pr-11), its limit; close one or raise the limit (name)"
eq "no deploy" 0 "$(count POST '/deployments$')"
eq "no comment" 0 "$(count GET '^/repos/')"
summary_has "Opening the preview environment was refused (409)"

echo "-- a refused deploy of a preview: the summary says so, no comment (it has no status to say)"
run_case preview-deploy-refused "$(ov "$GH" "$SRC" '{"deploy": {"post_error": {"status": 409, "error": {"code": "app_not_defined", "message": "the app has no services yet"}}}}')" "${PV[@]}"
exit_is 1
out_has "::error::Caravana answered 409 deploying app 'shop--pr-12--web': app_not_defined: the app has no services yet"
summary_has "The deploy was refused (409): app_not_defined: the app has no services yet"
eq "no comment" 0 "$(count POST '^/repos/')"

echo "-- a missing preview secret dies before anything is changed"
run_case preview-missing-secret "$(ov "$GH" "$SRC")" "${PV[@]}" CARAVANA_PREVIEW_SECRETS=
exit_is 1
out_has "::error::The input 'preview-secrets' has no value for: DB_PASS."
eq "nothing created" 0 "$(count POST '^/v1/')"
eq "nothing deleted" 0 "$(count DELETE '^/v1/')"
eq "no GitHub request" 0 "$(count GET '^/repos/')"

echo "-- there is no staging copy to make a preview from"
run_case preview-no-source "$(ov "$GH" '{"apps": {}}')" "${PV[@]}"
exit_is 1
out_has "::error::App web has no staging copy to make a preview from"
eq "nothing created" 0 "$(count POST '^/v1/')"
run_case preview-from-other "$(ov "$GH" '{"apps": {}}')" "${PV[@]}" CARAVANA_PREVIEW_FROM=qa
out_has "App web has no qa copy to make a preview from ('shop--qa--web' does not exist)"

echo "-- a fork gets no secrets, so no preview"
run_case preview-fork '{}' "${PV[@]}" CARAVANA_TOKEN= CARAVANA_GITHUB_TOKEN= "GITHUB_EVENT_PATH=$tmp/ev-fork.json"
exit_is 0
out_has "::notice::Pull request #12 comes from a fork"
no_requests
run_case preview-fork-other-action '{}' "${PV[@]}" CARAVANA_TOKEN= "GITHUB_EVENT_PATH=$tmp/ev-fork.json"
exit_is 0
no_requests
run_case preview-other-action '{}' "${PV[@]}" "GITHUB_EVENT_PATH=$tmp/ev-labeled.json"
exit_is 0
out_has "::notice::A pull request 'labeled' event makes no preview change"
no_requests

echo "-- preview inputs that are refused before any request"
bad_input preview-value "'preview'" CARAVANA_PREVIEW=yes
bad_input preview-app "'app' can't be used with 'preview'" "${PV[@]}" CARAVANA_APP=web
bad_input preview-environment "'environment' can't be used with 'preview'" "${PV[@]}" CARAVANA_ENVIRONMENT=staging
bad_input preview-promote "'promote' can't be used with 'preview'" "${PV[@]}" CARAVANA_PROMOTE=production
bad_input preview-definition "'definition' can't be used with 'preview'" "${PV[@]}" "CARAVANA_DEFINITION=$tmp/def.json"
bad_input preview-no-project "'project' is empty" "${PV[@]}" CARAVANA_PROJECT=
bad_input preview-no-name "'name' is empty" "${PV[@]}" CARAVANA_NAME=
bad_input preview-wait "needs 'wait' to be true" "${PV[@]}" CARAVANA_WAIT=false
bad_input preview-no-image "'image' is empty" "${PV[@]}" CARAVANA_IMAGE=
bad_input preview-from-name "'preview-from'" "${PV[@]}" CARAVANA_PREVIEW_FROM=Staging
bad_input preview-domain-bad "'preview-domain'" "${PV[@]}" 'CARAVANA_PREVIEW_DOMAIN=pr-{pr}_web.example.com'
bad_input preview-secret-no-equals "'preview-secrets' has a line without '='" "${PV[@]}" CARAVANA_PREVIEW_SECRETS=justaname
bad_input preview-secret-name "'preview-secrets' has a name" "${PV[@]}" 'CARAVANA_PREVIEW_SECRETS=1BAD=x'
bad_input preview-secret-empty "gives no value for DB_PASS" "${PV[@]}" 'CARAVANA_PREVIEW_SECRETS=DB_PASS='
bad_input preview-gh-token-chars "'github-token'" "${PV[@]}" 'CARAVANA_GITHUB_TOKEN=ghs_a"b'
bad_input preview-wrong-event "this run is a 'push' event" "${PV[@]}" GITHUB_EVENT_NAME=push
bad_input preview-no-number "no pull request number" "${PV[@]}" "GITHUB_EVENT_PATH=$tmp/ev-nonumber.json"
run_case preview-closed-needs-no-image-or-secrets '{}' "${PV[@]}" CARAVANA_IMAGE= CARAVANA_PREVIEW_SECRETS= CARAVANA_PREVIEW_DOMAIN= "GITHUB_EVENT_PATH=$tmp/ev-closed.json"
exit_is 0
eq "closed still deletes" 1 "$(count DELETE '^/v1/apps/shop--pr-12--web$')"

echo "-- the target service of a preview"
run_case preview-two-services-no-service "$(ov "$GH" "$SRC")" "${PV[@]}" CARAVANA_SERVICE=
exit_is 1
out_has "App 'shop--pr-12--web' has 2 services (web, worker): give the input 'service'"
eq "nothing created" 0 "$(count POST '^/v1/')"

echo "== static sites"
SITEPATH='^/v1/apps/[^/]+/site'
SITEAPP='{"app": {"defined": true, "revision": "0123456789abcdef", "app": {"id": "landing", "source": {"kind": "site"},
  "services": [{"name": "web", "image": "caddy@sha256:'"$(printf 'e%.0s' $(seq 1 64))"'"}]}}}'
printf '<!doctype html><title>x</title>' > "$tmp/landing.html"
mkdir -p "$tmp/dist/assets"
printf '<!doctype html>' > "$tmp/dist/index.html"
printf 'body{}' > "$tmp/dist/assets/app.css"
printf 'x' > "$tmp/notes.txt"

run_case site-new-html '{"app": null}' CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html"
exit_is 0
outputs_has mode=upload-site
outputs_has status=healthy
eq "one upload" 1 "$(count PUT "$SITEPATH")"
eq "content type" text/html "$(req PUT "$SITEPATH" 0 '.headers["content-type"]')"
eq "a create" '*' "$(req PUT "$SITEPATH" 0 '.headers["if-none-match"]')"
eq "the file as it is" "$(wc -c < "$tmp/landing.html" | tr -d ' ')" "$(req PUT "$SITEPATH" 0 '.bytes')"
origin_sent PUT "$SITEPATH"
summary_has "uploaded the static site"

run_case site-folder-existing "$SITEAPP" CARAVANA_APP=landing "CARAVANA_SITE=$tmp/dist" CARAVANA_SINGLE_PAGE=true
exit_is 0
eq "content type" application/gzip "$(req PUT "$SITEPATH" 0 '.headers["content-type"]')"
eq "an edit" '"0123456789abcdef"' "$(req PUT "$SITEPATH" 0 '.headers["if-match"]')"
eq "single page asked" "/v1/apps/landing/site?singlePage=true" "$(req PUT "$SITEPATH" 0 '.path')"

run_case site-stale-once "$(jq -s '.[0] * .[1]' <(printf '%s' "$SITEAPP") <(printf '{"site": {"stale_once": 1}}'))" \
  CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html"
exit_is 0
eq "two uploads" 2 "$(count PUT "$SITEPATH")"
eq "the new revision" '"fedcba9876543210"' "$(req PUT "$SITEPATH" -1 '.headers["if-match"]')"

run_case site-refused "$(jq -s '.[0] * .[1]' <(printf '%s' "$SITEAPP") \
  <(printf '{"site": {"post_error": {"status": 422, "error": {"code": "site_refused", "message": "\\"../x\\" climbs out of the site'"'"'s folder.", "field": "site"}}}}'))" \
  CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html"
exit_is 1
out_has "site_refused"

run_case site-and-image '{}' CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html" "CARAVANA_IMAGE=$IMG"
exit_is 1
out_has "Give the input 'site' or 'image', not both"
no_requests

run_case site-wrong-kind '{}' CARAVANA_APP=landing "CARAVANA_SITE=$tmp/notes.txt"
exit_is 1
out_has "must be an .html file, a .zip, a .tar.gz or a folder"
no_requests

run_case site-single-page-alone '{}' CARAVANA_APP=landing CARAVANA_SINGLE_PAGE=true
exit_is 1
out_has "The input 'single-page' needs the input 'site'."

echo "-- the site's backup destination"
run_case site-destination-and-single-page "$SITEAPP" CARAVANA_APP=landing "CARAVANA_SITE=$tmp/dist" \
  CARAVANA_SINGLE_PAGE=true CARAVANA_SITE_DESTINATION=archive-2
exit_is 0
eq "both in the query" "/v1/apps/landing/site?singlePage=true&destination=archive-2" "$(req PUT "$SITEPATH" 0 '.path')"

run_case site-destination-alone "$SITEAPP" CARAVANA_APP=landing "CARAVANA_SITE=$tmp/dist" CARAVANA_SITE_DESTINATION=archive-b
exit_is 0
eq "destination only" "/v1/apps/landing/site?destination=archive-b" "$(req PUT "$SITEPATH" 0 '.path')"

run_case site-destination-without-site '{}' CARAVANA_APP=landing CARAVANA_SITE_DESTINATION=archive
exit_is 1
out_has "The input 'site-destination' needs the input 'site'."
no_requests

run_case site-destination-bad-value '{}' CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html" 'CARAVANA_SITE_DESTINATION=a b&c=d'
exit_is 1
out_has "The input 'site-destination' ('a b&c=d') must be the name of a backup destination"
no_requests

run_case site-destination-uppercase '{}' CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html" CARAVANA_SITE_DESTINATION=Archive.S3
exit_is 1
out_has "The input 'site-destination' ('Archive.S3') must be the name of a backup destination: 1 to 32 lowercase letters"
no_requests

echo "-- the site's domain"
run_case site-domain-alone "$SITEAPP" CARAVANA_APP=landing "CARAVANA_SITE=$tmp/dist" CARAVANA_SITE_DOMAIN=Docs.Example.com
exit_is 0
eq "domain only, lowercased" "/v1/apps/landing/site?domain=docs.example.com" "$(req PUT "$SITEPATH" 0 '.path')"
summary_has '| Domain | `docs.example.com` |'

run_case site-domain-all-three "$SITEAPP" CARAVANA_APP=landing "CARAVANA_SITE=$tmp/dist" \
  CARAVANA_SINGLE_PAGE=true CARAVANA_SITE_DESTINATION=archive-2 CARAVANA_SITE_DOMAIN=www.example.com
exit_is 0
eq "all three in the query" "/v1/apps/landing/site?singlePage=true&destination=archive-2&domain=www.example.com" "$(req PUT "$SITEPATH" 0 '.path')"

run_case site-domain-without-site '{}' CARAVANA_APP=landing CARAVANA_SITE_DOMAIN=www.example.com
exit_is 1
out_has "The input 'site-domain' needs the input 'site'."
no_requests

run_case site-domain-bad-value '{}' CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html" 'CARAVANA_SITE_DOMAIN=a b&c=d'
exit_is 1
out_has "The input 'site-domain' ('a b&c=d') is not a host name: use lowercase letters, digits, '-' and '.', like www.example.com."
no_requests

run_case site-domain-underscore '{}' CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html" CARAVANA_SITE_DOMAIN=x_y.com
exit_is 1
out_has "The input 'site-domain' ('x_y.com') is not a host name"
no_requests

echo "-- site and preview"
run_case site-preview-open '{}' "${PV[@]}" CARAVANA_IMAGE= "CARAVANA_SITE=$tmp/landing.html"
exit_is 1
out_has "The input 'site' can't be used with 'preview' yet"
out_lacks "'image' is empty"
no_requests

run_case site-preview-closed '{}' "${PV[@]}" CARAVANA_IMAGE= "CARAVANA_SITE=$tmp/landing.html" "GITHUB_EVENT_PATH=$tmp/ev-closed.json"
exit_is 1
out_has "The input 'site' can't be used with 'preview' yet"
no_requests

echo "-- another writer makes the app first"
run_case site-exists-once "$(jq -c -n '{app: null, site: {exists_once: true}}')" CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html"
exit_is 0
eq "two uploads" 2 "$(count PUT "$SITEPATH")"
eq "the first is a create" '*' "$(req PUT "$SITEPATH" 0 '.headers["if-none-match"]')"
eq "the second is an edit" '"0123456789abcdef"' "$(req PUT "$SITEPATH" 1 '.headers["if-match"]')"
eq "the app was read again" 2 "$(count GET '^/v1/apps/landing$')"
out_has "The app was made since it was read; reading it again and retrying once."

echo "-- refusals reach the job summary"
run_case site-no-backup-destination "$(jq -s '.[0] * .[1]' <(printf '%s' "$SITEAPP") \
  <(printf '{"site": {"post_error": {"status": 409, "error": {"code": "no_backup_destination", "message": "no backup destination is set"}}}}'))" \
  CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html"
exit_is 1
out_has "::error::Caravana answered 409 deploying app 'landing': no_backup_destination: no backup destination is set - Add a backup destination in Caravana (Settings > Backup storage)"
summary_has "The deploy was refused (409): no_backup_destination: no backup destination is set"
summary_has "Add a backup destination in Caravana (Settings > Backup storage)"
eq "one upload, no retry" 1 "$(count PUT "$SITEPATH")"

site_refusal() { # STATUS CODE MESSAGE, on the field domain
  jq -s '.[0] * .[1]' <(printf '%s' "$SITEAPP") \
    <(jq -n --arg s "$1" --arg c "$2" --arg m "$3" \
      '{site: {post_error: {status: ($s | tonumber), error: {code: $c, message: $m, field: "domain"}}}}')
}

run_case site-domain-taken "$(site_refusal 409 domain_taken "another app has docs.example.com")" \
  CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html" CARAVANA_SITE_DOMAIN=docs.example.com
exit_is 1
out_has "::error::Caravana answered 409 deploying app 'landing': domain_taken: another app has docs.example.com (domain) - Another app has the host in 'site-domain': remove it there or choose another."
summary_has "The deploy was refused (409): domain_taken: another app has docs.example.com (domain)"
summary_has "Another app has the host in 'site-domain'"

run_case site-domain-dns-record "$(site_refusal 409 dns_record_exists "docs.example.com has a record that points elsewhere")" \
  CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html" CARAVANA_SITE_DOMAIN=docs.example.com
exit_is 1
out_has "dns_record_exists: docs.example.com has a record that points elsewhere (domain) - The DNS record of the host in 'site-domain' points elsewhere"
summary_has "The DNS record of the host in 'site-domain' points elsewhere: change or remove it in the DNS zone, or choose another host."

run_case site-domain-not-allowed "$(site_refusal 403 not_allowed "adding a domain needs maintain")" \
  CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html" CARAVANA_SITE_DOMAIN=docs.example.com
exit_is 1
out_has "::error::Caravana answered 403 deploying app 'landing': not_allowed: adding a domain needs maintain (domain). Adding the domain in 'site-domain' needs maintain on the app's environment: the token's person has less."
out_lacks "a deploy token works only for its own app"
summary_has "The deploy was refused (403): not_allowed: adding a domain needs maintain (domain) - Adding the domain in 'site-domain' needs maintain"

run_case site-refused-entry "$(jq -s '.[0] * .[1]' <(printf '%s' "$SITEAPP") \
  <(printf '{"site": {"post_error": {"status": 422, "error": {"code": "site_refused", "message": "\\"../x\\" climbs out of the site'"'"'s folder.", "field": "site"}}}}'))" \
  CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html"
exit_is 1
out_has "Fix the entry of the site that Caravana names, then run the step again."
summary_has '"../x" climbs out of the site'"'"'s folder.'
summary_has "Fix the entry of the site that Caravana names, then run the step again."

run_case site-store-unavailable "$(jq -s '.[0] * .[1]' <(printf '%s' "$SITEAPP") \
  <(printf '{"site": {"post_error": {"status": 502, "error": {"code": "site_store_unavailable", "message": "the backup destination refused the archive"}}}}'))" \
  CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html"
exit_is 1
summary_has "The backup destination did not take the archive: check it in Caravana, then run the step again."

run_case site-not-a-site "$(jq -s '.[0] * .[1]' <(printf '%s' "$SITEAPP") \
  <(printf '{"site": {"post_error": {"status": 409, "error": {"code": "not_a_site", "message": "app landing is not a static site"}}}}'))" \
  CARAVANA_APP=landing "CARAVANA_SITE=$tmp/landing.html"
exit_is 1
summary_has "The app serves something else than a static site: use another name."

# A redeploy of a site app (no site given) can need an archive that is gone.
run_case site-redeploy-archive-missing "$(jq -s '.[0] * .[1]' <(printf '%s' "$SITEAPP") \
  <(printf '{"deploy": {"post_error": {"status": 409, "error": {"code": "site_archive_missing", "message": "the site archive of that version is no longer kept"}}}}'))" \
  CARAVANA_APP=landing
exit_is 1
outputs_has mode=redeploy
out_has "upload the site again with the input 'site'."
summary_has "The deploy was refused (409): site_archive_missing: the site archive of that version is no longer kept"
summary_has "upload the site again with the input 'site'."

# Any refused deploy writes the summary, with or without a hint.
run_case image-refused-summary "$(ov '{"deploy": {"post_error": {"status": 409, "error": {"code": "app_not_defined", "message": "the app has no services yet"}}}}')" \
  CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 1
summary_has "The deploy was refused (409): app_not_defined: the app has no services yet"

echo "== the token in the log"
# A token no real run would have, to prove masking and stdin are not luck of
# the default: characters a Caravana token can contain, shell-hostile ones too.
run_case odd-token '{"token": "cvat_a+b/c=d.e~f-g_h"}' 'CARAVANA_TOKEN=cvat_a+b/c=d.e~f-g_h' CARAVANA_APP=web "CARAVANA_IMAGE=$IMG"
exit_is 0
eq "token sent intact" "Bearer cvat_a+b/c=d.e~f-g_h" "$(req POST "$DEPLOYS" 0 '.headers.authorization')"
eq "first line is the mask" "::add-mask::cvat_a+b/c=d.e~f-g_h" "$(head -n 1 "$out")"

echo
if [ "$failures" -eq 0 ]; then
  echo "All $checks checks passed."
else
  echo "$failures of $checks checks failed."
  exit 1
fi

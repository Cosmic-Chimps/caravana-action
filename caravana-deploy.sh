#!/usr/bin/env bash
# Deploy an app to Caravana, wait for the rollout, and optionally promote it.
#
# This is the script behind the caravana-action GitHub Action (see action.yml
# and README.md). It talks only to Caravana's public HTTP API, with curl and
# jq, so other CI systems can call it too.
#
# Inputs, all environment variables:
#   CARAVANA_URL          console address, e.g. https://caravana.example.com (required)
#   CARAVANA_TOKEN        an API token or deploy token, cvat_... (required)
#   CARAVANA_APP          the app ID, OR
#   CARAVANA_PROJECT, CARAVANA_ENVIRONMENT, CARAVANA_NAME   its place
#   CARAVANA_IMAGE        the image to deploy, e.g. ghcr.io/owner/app@sha256:...
#   CARAVANA_SERVICE      which service gets the image (needed with several)
#   CARAVANA_DEFINITION   path to a JSON file with an App, to define the app
#   CARAVANA_SITE         a static site to upload: an .html file, a .zip, a .tar.gz
#                         or a folder (packed into a tar.gz); Caravana 0.24 or later
#   CARAVANA_SINGLE_PAGE  with CARAVANA_SITE: "true" serves /index.html for every
#                         path the site has no file for, "false" turns that off,
#                         empty keeps the app's choice
#   CARAVANA_SITE_DESTINATION  with CARAVANA_SITE: the name of the Caravana backup
#                         destination to keep the site in; empty lets Caravana
#                         choose (changing it needs a token with maintain)
#   CARAVANA_SITE_DOMAIN  with CARAVANA_SITE: a host the site is served at; a new site
#                         gets it, a stored site that lacks it gains it beside its
#                         others, one it has changes nothing (adding it needs maintain
#                         on the app's environment); Caravana 0.25 or later
#   CARAVANA_WAIT         "true" (default) waits for the rollout; "false" does not
#   CARAVANA_TIMEOUT      seconds to wait (default 600)
#   CARAVANA_PROMOTE      an environment to promote to once healthy
#   CARAVANA_FAIL_ON_SUPERSEDED  "true" fails the step when a newer deploy won
#   CARAVANA_POLL_SECONDS seconds between reads of a rollout (default 5)
# Preview mode (a pull request gets its own environment, pr-<number>):
#   CARAVANA_PREVIEW      "true" turns it on (needs CARAVANA_PROJECT and CARAVANA_NAME;
#                         CARAVANA_APP, CARAVANA_ENVIRONMENT and CARAVANA_PROMOTE are refused)
#   CARAVANA_PREVIEW_FROM the environment whose app is copied (default staging)
#   CARAVANA_PREVIEW_DOMAIN  the preview's host, {pr} is the pull request number
#   CARAVANA_PREVIEW_SECRETS lines NAME=value for the copied app's plain secrets
#   CARAVANA_GITHUB_TOKEN for the pull request comment (empty: no comment)
# From GitHub Actions, when set: GITHUB_SHA, GITHUB_REF, GITHUB_ACTOR,
# GITHUB_SERVER_URL, GITHUB_REPOSITORY, GITHUB_RUN_ID (sent as origin headers),
# GITHUB_OUTPUT and GITHUB_STEP_SUMMARY (outputs and the job summary);
# in preview mode also GITHUB_EVENT_NAME, GITHUB_EVENT_PATH,
# GITHUB_HEAD_REF (the origin ref, in the place of GITHUB_REF) and
# GITHUB_API_URL (default https://api.github.com).
#
# The tokens go to curl on stdin as a config line, never as an argument, and
# are never printed.
set -euo pipefail

# ---------------------------------------------------------------- messages

# A workflow command must stay on one line, and Caravana's text could hold
# line breaks.
oneline() { printf '%s' "$1" | tr '\r\n' '  '; }
error()   { echo "::error::$(oneline "$1")"; }
warning() { echo "::warning::$(oneline "$1")"; }
notice()  { echo "::notice::$(oneline "$1")"; }
die()     { error "$1"; exit 1; }

# ------------------------------------------------------------------ inputs

for tool in curl jq; do
  command -v "$tool" > /dev/null 2>&1 || die "$tool is not installed on this runner; the action needs curl and jq."
done

URL="${CARAVANA_URL:-}"
TOKEN="${CARAVANA_TOKEN:-}"
APP_INPUT="${CARAVANA_APP:-}"
PROJECT="${CARAVANA_PROJECT:-}"
ENVIRONMENT="${CARAVANA_ENVIRONMENT:-}"
NAME="${CARAVANA_NAME:-}"
IMAGE="${CARAVANA_IMAGE:-}"
SERVICE="${CARAVANA_SERVICE:-}"
DEFINITION="${CARAVANA_DEFINITION:-}"
SITE="${CARAVANA_SITE:-}"
SINGLE_PAGE="${CARAVANA_SINGLE_PAGE:-}"
SITE_DESTINATION="${CARAVANA_SITE_DESTINATION:-}"
SITE_DOMAIN="${CARAVANA_SITE_DOMAIN:-}"
WAIT="${CARAVANA_WAIT:-true}"
TIMEOUT="${CARAVANA_TIMEOUT:-600}"
PROMOTE="${CARAVANA_PROMOTE:-}"
FAIL_ON_SUPERSEDED="${CARAVANA_FAIL_ON_SUPERSEDED:-false}"
POLL_SECONDS="${CARAVANA_POLL_SECONDS:-5}"
PREVIEW="${CARAVANA_PREVIEW:-false}"
PREVIEW_FROM="${CARAVANA_PREVIEW_FROM:-staging}"
PREVIEW_DOMAIN="${CARAVANA_PREVIEW_DOMAIN:-}"
PREVIEW_SECRETS="${CARAVANA_PREVIEW_SECRETS:-}"
GH_TOKEN="${CARAVANA_GITHUB_TOKEN:-}"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Masking comes first: from here on the token may not appear anywhere.
if [ -n "$TOKEN" ]; then
  echo "::add-mask::$TOKEN"
fi

case "$PREVIEW" in true|false) ;; *) die "The input 'preview' must be 'true' or 'false' (got '$PREVIEW')." ;; esac

# ------------------------------------------------------- preview: the event

# Everything about the pull request is read before the token is checked: a pull
# request from a fork gets no secrets, so its token is empty and that is not an
# error. PR_MODE is "open" (opened, synchronize, reopened) or "close".
PR_NUMBER=""
PR_MODE=""
if [ "$PREVIEW" = true ]; then
  # The GitHub token and every preview secret value are masked at once. A
  # value is never put in a message, an argument or the outputs.
  if [ -n "$GH_TOKEN" ]; then
    echo "::add-mask::$GH_TOKEN"
    if ! printf '%s' "$GH_TOKEN" | grep -Eq '^[A-Za-z0-9._~+/=-]+$'; then
      die "The input 'github-token' has characters a GitHub token never has (check for quotes, spaces or line breaks)."
    fi
  fi
  : > "$work/psecrets.txt"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) die "The input 'preview-secrets' has a line without '=': each line is NAME=value." ;; esac
    pname="${line%%=*}"
    pvalue="${line#*=}"
    if [ -n "$pvalue" ]; then echo "::add-mask::$pvalue"; fi
    if ! printf '%s' "$pname" | grep -Eq '^[A-Za-z_][A-Za-z0-9_]*$'; then
      die "The input 'preview-secrets' has a name that is not a secret name (letters, digits and '_', not starting with a digit): '$pname'."
    fi
    [ -n "$pvalue" ] || die "The input 'preview-secrets' gives no value for $pname."
    printf '%s=%s\n' "$pname" "$pvalue" >> "$work/psecrets.txt"
  done <<< "$PREVIEW_SECRETS"
  # NAME -> value, as JSON, for jq to read from a file (never from an argument).
  jq -nR '[inputs | index("=") as $i | {(.[:$i]): .[$i+1:]}] | add // {}' < "$work/psecrets.txt" > "$work/psecrets.json"

  case "${GITHUB_EVENT_NAME:-}" in
    pull_request|pull_request_target) ;;
    *) die "The input 'preview' works on pull_request events, but this run is a '${GITHUB_EVENT_NAME:-non-GitHub}' event." ;;
  esac
  if [ -z "${GITHUB_EVENT_PATH:-}" ] || [ ! -f "$GITHUB_EVENT_PATH" ]; then
    die "The input 'preview' needs the event file (GITHUB_EVENT_PATH) of the pull request."
  fi
  PR_NUMBER="$(jq -r '.pull_request.number // .number // ""' "$GITHUB_EVENT_PATH" 2> /dev/null)" ||
    die "The event file is not JSON."
  PR_ACTION="$(jq -r '.action // ""' "$GITHUB_EVENT_PATH")"
  PR_FORK="$(jq -r '.pull_request.head.repo.fork // false' "$GITHUB_EVENT_PATH")"
  if ! printf '%s' "$PR_NUMBER" | grep -Eq '^[1-9][0-9]{0,8}$'; then
    die "The event file has no pull request number."
  fi
  if [ "$PR_FORK" = true ] && [ -z "$TOKEN" ]; then
    notice "Pull request #$PR_NUMBER comes from a fork: pull requests from forks get no preview, GitHub gives them no secrets."
    exit 0
  fi
  case "$PR_ACTION" in
    opened|synchronize|reopened) PR_MODE=open ;;
    closed) PR_MODE=close ;;
    *)
      notice "A pull request '$PR_ACTION' event makes no preview change (only opened, synchronize, reopened and closed do)."
      exit 0
      ;;
  esac
fi

[ -n "$URL" ]   || die "The input 'url' is empty: give your Caravana address, for example https://caravana.example.com."
[ -n "$TOKEN" ] || die "The input 'token' is empty: give an API token or a deploy token (store it as a repository secret)."

# The token is written into a curl config line, so a character that could end
# the line or the quoted string is refused (a real token never has one). The
# message does not repeat the token.
if ! printf '%s' "$TOKEN" | grep -Eq '^[A-Za-z0-9._~+/=-]+$'; then
  die "The input 'token' has characters a Caravana token never has (check for quotes, spaces or line breaks)."
fi

case "$URL" in
  https://*) ;;
  http://127.0.0.1|http://127.0.0.1[:/]*|http://localhost|http://localhost[:/]*|http://\[::1\]*) ;;
  http://*) warning "The input 'url' is plain http: the token travels unencrypted. Use https." ;;
  *) die "The input 'url' must start with https:// (got '$URL')." ;;
esac
base="${URL%/}"

case "$WAIT" in true|false) ;; *) die "The input 'wait' must be 'true' or 'false' (got '$WAIT')." ;; esac
case "$FAIL_ON_SUPERSEDED" in true|false) ;; *) die "The input 'fail-on-superseded' must be 'true' or 'false' (got '$FAIL_ON_SUPERSEDED')." ;; esac
case "$TIMEOUT" in
  ''|*[!0-9]*|0) die "The input 'timeout' must be a whole number of seconds above 0 (got '$TIMEOUT')." ;;
esac

LABEL_RE='^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'

# valid_name INPUT VALUE: a lowercase DNS label that does not contain "--".
valid_name() {
  if ! printf '%s' "$2" | grep -Eq "$LABEL_RE" || [ "${2#*--}" != "$2" ]; then
    die "The input '$1' ('$2') must be a lowercase name: a-z, 0-9 and '-', at most 63 characters, no '--'."
  fi
}

# Preview mode: the environment is pr-<number> and the app is
# <project>--pr-<number>--<name>, so the inputs that name another place are
# refused, each by name.
preview_host=""
if [ "$PREVIEW" = true ]; then
  # First, so a site never meets another refusal (the missing image, say) on its
  # way to this one, whatever the pull request event is.
  [ -z "$SITE" ]         || die "The input 'site' can't be used with 'preview' yet: upload the site to a staging app and promote it."
  [ -z "$APP_INPUT" ]    || die "The input 'app' can't be used with 'preview': give 'project' and 'name' (the environment is pr-$PR_NUMBER)."
  [ -z "$ENVIRONMENT" ]  || die "The input 'environment' can't be used with 'preview': the preview's environment is pr-$PR_NUMBER."
  [ -z "$PROMOTE" ]      || die "The input 'promote' can't be used with 'preview': a preview is not promoted."
  [ -z "$DEFINITION" ]   || die "The input 'definition' can't be used with 'preview': the preview is made from the app in '$PREVIEW_FROM'."
  [ -n "$PROJECT" ]      || die "The input 'project' is empty: 'preview' needs 'project' and 'name'."
  [ -n "$NAME" ]         || die "The input 'name' is empty: 'preview' needs 'project' and 'name'."
  [ "$WAIT" = true ]     || die "The input 'preview' needs 'wait' to be true: the pull request comment says whether the preview is healthy."
  if [ "$PR_MODE" = open ] && [ -z "$IMAGE" ]; then
    die "The input 'image' is empty: a preview needs the image the pull request built."
  fi
  valid_name preview-from "$PREVIEW_FROM"
  ENVIRONMENT="pr-$PR_NUMBER"
  if [ -n "$PREVIEW_DOMAIN" ] && [ "$PR_MODE" = open ]; then
    preview_host="$(printf '%s' "${PREVIEW_DOMAIN//\{pr\}/$PR_NUMBER}" | tr '[:upper:]' '[:lower:]')"
    if [ "${#preview_host}" -gt 253 ] || ! printf '%s' "$preview_host" | grep -Eq '^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$'; then
      die "The input 'preview-domain' ('$PREVIEW_DOMAIN') does not make a host name for pull request $PR_NUMBER: use lowercase letters, digits, '-' and '.', with {pr} for the number."
    fi
    if [ "${PREVIEW_DOMAIN#*\{pr\}}" = "$PREVIEW_DOMAIN" ]; then
      warning "The input 'preview-domain' has no {pr}: every pull request would ask for the same host, and only one preview can have it."
    fi
  fi
fi

# The app ID: the bare name in project "default", environment "production";
# otherwise <project>--<environment>--<name>. This is Caravana's rule.
if [ -n "$APP_INPUT" ]; then
  if [ -n "$PROJECT$ENVIRONMENT$NAME" ]; then
    die "Give the input 'app', or 'project' with 'environment' and 'name', not both."
  fi
  APP_ID="$APP_INPUT"
  if [ "${APP_ID#*--}" = "$APP_ID" ]; then
    valid_name app "$APP_ID"
  else
    rest="${APP_ID#*--}"
    p="${APP_ID%%--*}"
    e="${rest%%--*}"
    n="${rest#*--}"
    if [ "${rest#*--}" = "$rest" ] || [ "${n#*--}" != "$n" ]; then
      die "The input 'app' ('$APP_ID') must be a name, or <project>--<environment>--<name>."
    fi
    valid_name app-project "$p"
    valid_name app-environment "$e"
    valid_name app-name "$n"
    if [ "$p" = default ] && [ "$e" = production ]; then
      die "The input 'app' ('$APP_ID') should be written '$n' (the bare name) for project default, environment production."
    fi
  fi
else
  [ -n "$PROJECT" ]     || die "Give the input 'app', or all of 'project', 'environment' and 'name' ('project' is empty)."
  [ -n "$ENVIRONMENT" ] || die "Give the input 'app', or all of 'project', 'environment' and 'name' ('environment' is empty)."
  [ -n "$NAME" ]        || die "Give the input 'app', or all of 'project', 'environment' and 'name' ('name' is empty)."
  valid_name project "$PROJECT"
  valid_name environment "$ENVIRONMENT"
  valid_name name "$NAME"
  if [ "$PROJECT" = default ] && [ "$ENVIRONMENT" = production ]; then
    APP_ID="$NAME"
  else
    APP_ID="$PROJECT--$ENVIRONMENT--$NAME"
  fi
fi

if [ -n "$SERVICE" ]; then valid_name service "$SERVICE"; fi
if [ -n "$PROMOTE" ]; then
  valid_name promote "$PROMOTE"
  [ "$WAIT" = true ] || die "The input 'promote' needs 'wait' to be true: a promotion starts from a healthy deployment."
fi
# A static site (Caravana feature 064): the file is sent as it is; a folder is
# packed into a tar.gz. Caravana checks every entry and refuses links naming
# them, so nothing more is checked here than what makes a request at all.
SITE_FILE=""
SITE_TYPE=""
SITE_MAX=$((50 * 1024 * 1024))
if [ -n "$SITE" ]; then
  [ -z "$IMAGE" ]      || die "Give the input 'site' or 'image', not both: a static site has no image of its own."
  [ -z "$DEFINITION" ] || die "Give the input 'site' or 'definition', not both: the site is the app's definition."
  if [ -d "$SITE" ]; then
    SITE_FILE="$work/site.tar.gz"
    # COPYFILE_DISABLE: macOS's tar would add ._* entries (AppleDouble metadata),
    # which Caravana skips with a warning. GNU tar ignores it.
    COPYFILE_DISABLE=1 tar -czf "$SITE_FILE" -C "$SITE" . 2> "$work/tar.err" ||
      die "The input 'site' ('$SITE') could not be packed: $(head -c 200 "$work/tar.err")."
    SITE_TYPE=application/gzip
  elif [ -f "$SITE" ]; then
    SITE_FILE="$SITE"
    case "$(printf '%s' "$SITE" | tr '[:upper:]' '[:lower:]')" in
      *.html|*.htm) SITE_TYPE=text/html ;;
      *.zip) SITE_TYPE=application/zip ;;
      *.tar.gz|*.tgz) SITE_TYPE=application/gzip ;;
      *) die "The input 'site' ('$SITE') must be an .html file, a .zip, a .tar.gz or a folder." ;;
    esac
  else
    die "The input 'site' ('$SITE') is not a file or a folder."
  fi
  site_bytes="$(wc -c < "$SITE_FILE" | tr -d ' ')"
  if [ "$site_bytes" -gt "$SITE_MAX" ]; then
    die "The site is $((site_bytes / 1024 / 1024)) MB packed; Caravana takes at most 50 MB."
  fi
  case "$SINGLE_PAGE" in ''|true|false) ;; *) die "The input 'single-page' must be 'true', 'false' or empty (got '$SINGLE_PAGE')." ;; esac
  # Caravana's rule for a destination's name (validateDestination), which also
  # keeps the query string free of anything that needs escaping.
  if [ -n "$SITE_DESTINATION" ] && ! printf '%s' "$SITE_DESTINATION" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$'; then
    die "The input 'site-destination' ('$SITE_DESTINATION') must be the name of a backup destination: 1 to 32 lowercase letters, digits or '-', starting and ending with a letter or digit."
  fi
  # A host name as preview-domain's, lowercased as Caravana does; this also
  # keeps the query string free of anything that needs escaping.
  if [ -n "$SITE_DOMAIN" ]; then
    site_host="$(printf '%s' "$SITE_DOMAIN" | tr '[:upper:]' '[:lower:]')"
    if [ "${#site_host}" -gt 253 ] || ! printf '%s' "$site_host" | grep -Eq '^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$'; then
      die "The input 'site-domain' ('$SITE_DOMAIN') is not a host name: use lowercase letters, digits, '-' and '.', like www.example.com."
    fi
    SITE_DOMAIN="$site_host"
  fi
else
  [ -z "$SINGLE_PAGE" ]      || die "The input 'single-page' needs the input 'site'."
  [ -z "$SITE_DESTINATION" ] || die "The input 'site-destination' needs the input 'site'."
  [ -z "$SITE_DOMAIN" ]      || die "The input 'site-domain' needs the input 'site'."
fi

if [ -n "$DEFINITION" ]; then
  [ -f "$DEFINITION" ] || die "The input 'definition' ('$DEFINITION') is not a file."
  jq -e 'type == "object"' "$DEFINITION" > /dev/null 2>&1 ||
    die "The input 'definition' ('$DEFINITION') is not a JSON file holding an app: {\"source\":{\"kind\":\"image\"},\"services\":[...]}."
fi

body="$work/body"
headers="$work/headers"

# ----------------------------------------------------------------- outputs

# set_output NAME VALUE, when the runner gave us a file for it.
set_output() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf '%s=%s\n' "$1" "$(oneline "$2")" >> "$GITHUB_OUTPUT"
  fi
}

set_output app-id "$APP_ID"

# The job summary's table rows and its closing note, written at the end
# (write_summary, below).
summary_lines=()
summary_note=""
add_summary() { summary_lines+=("$1"); }

# --------------------------------------------------------------- origin

# The origin headers say where the deploy came from. Each is sent only when
# its source is set and fits Caravana's rule for it (a header that breaks a
# rule would be refused, and an origin is never worth a failed deploy).
origin_args=()

# printable VALUE MAX: the printable ASCII part of VALUE, cut to MAX.
printable() { printf '%s' "$1" | LC_ALL=C tr -cd '[:print:]' | cut -c "1-$2"; }

add_origin() {
  if [ -n "$2" ]; then origin_args+=(-H "$1: $2"); fi
}

sha="${GITHUB_SHA:-}"
if printf '%s' "$sha" | grep -Eq '^[0-9a-fA-F]{7,64}$'; then add_origin Caravana-Origin-Commit "$sha"; fi
# A pull request run's GITHUB_REF is refs/pull/<n>/merge, which names no
# branch; a preview says the pull request's branch, GITHUB_HEAD_REF.
ref="${GITHUB_REF:-}"
if [ "$PREVIEW" = true ] && [ -n "${GITHUB_HEAD_REF:-}" ]; then ref="refs/heads/$GITHUB_HEAD_REF"; fi
add_origin Caravana-Origin-Ref "$(printable "$ref" 255)"
add_origin Caravana-Origin-Actor "$(printable "${GITHUB_ACTOR:-}" 100)"
add_origin Caravana-Origin-Repository "$(printable "${GITHUB_REPOSITORY:-}" 200)"
if [ -n "${GITHUB_SERVER_URL:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ] && [ -n "${GITHUB_RUN_ID:-}" ]; then
  run_url="$(printable "${GITHUB_SERVER_URL%/}/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID" 500)"
  case "$run_url" in https://*) add_origin Caravana-Origin-Run "$run_url" ;; esac
fi

# -------------------------------------------------------------- the calls

HTTP_CODE=""

# call METHOD PATH [curl args...]: one request. Leaves the status in
# HTTP_CODE, the answer in $body and the answer's headers in $headers. The
# token goes to curl on stdin as a config line, not as an argument, so it is in
# no process list. A request that gets no answer at all ends the script.
call() {
  local method="$1" path="$2"
  shift 2
  : > "$body"
  : > "$headers"
  if ! HTTP_CODE="$(printf 'header = "Authorization: Bearer %s"\n' "$TOKEN" |
    curl --silent --show-error --max-time 60 --config - \
      -X "$method" -o "$body" -D "$headers" -w '%{http_code}' "$@" "$base$path" 2> "$work/curl.err")"; then
    HTTP_CODE="000"
  fi
}

# call_or_die behaves as call and ends the script when nothing answered.
call_or_die() {
  call "$@"
  if [ "$HTTP_CODE" = "000" ]; then
    die "Could not reach $base: check the input 'url' ($(head -c 200 "$work/curl.err"))."
  fi
}

# describe_error: "code: message" from Caravana's error body, or the start of
# the body when it is something else (a proxy's page, say).
describe_error() {
  jq -er 'select(.error) | .error | "\(.code): \(.message)" + (if (.field // "") != "" then " (" + .field + ")" else "" end)' \
    "$body" 2> /dev/null || head -c 300 "$body" | tr '\r\n' '  '
}

error_code() { jq -r '.error.code // ""' "$body" 2> /dev/null || true; }
error_field() { jq -r '.error.field // ""' "$body" 2> /dev/null || true; }

# refusal_hint: what to do about the refusals that have a fix (empty for the
# others).
refusal_hint() {
  case "$(error_code)" in
    site_refused) echo "Fix the entry of the site that Caravana names, then run the step again." ;;
    no_backup_destination) echo "Add a backup destination in Caravana (Settings > Backup storage): Caravana keeps sites there." ;;
    site_store_unavailable) echo "The backup destination did not take the archive: check it in Caravana, then run the step again." ;;
    site_archive_missing) echo "The archive this deploy needs is no longer kept: upload the site again with the input 'site'." ;;
    not_a_site) echo "The app serves something else than a static site: use another name." ;;
    domain_taken) echo "Another app has the host in 'site-domain': remove it there or choose another." ;;
    dns_record_exists) echo "The DNS record of the host in 'site-domain' points elsewhere: change or remove it in the DNS zone, or choose another host." ;;
    not_allowed)
      if [ "$(error_field)" = domain ]; then
        echo "Adding the domain in 'site-domain' needs maintain on the app's environment: the token's person has less."
      fi
      ;;
  esac
}

# fail_http WHAT: the call just made answered something we can't go on from.
fail_http() {
  local hint
  case "$HTTP_CODE" in
    401) die "Caravana answered 401 $1: check the input 'token' (is it revoked, expired or for another host?)." ;;
    403)
      hint="$(refusal_hint)"
      die "Caravana answered 403 $1: $(describe_error). ${hint:-Check the input 'token': a deploy token works only for its own app.}"
      ;;
    *)
      if [ "$(error_code)" = app_stopped ]; then
        die "The app is stopped: start it first (Caravana said $(describe_error))."
      fi
      hint="$(refusal_hint)"
      die "Caravana answered $HTTP_CODE $1: $(describe_error)${hint:+ - $hint}"
      ;;
  esac
}

# refused SUBJECT WHAT: the call just made was refused. The job summary says
# so (with the hint, when there is one), then the step fails as fail_http does.
# In preview mode nothing is commented: a refused deploy has no status to say.
refused() {
  local hint
  hint="$(refusal_hint)"
  summary_note="$1 was refused ($HTTP_CODE): $(describe_error)${hint:+ - $hint}"
  write_summary
  fail_http "$2"
}

# location_of: the Location header's path, or empty.
location_of() {
  tr -d '\r' < "$headers" | awk 'tolower($1) == "location:" { print $2 }' | tail -n 1
}

# ------------------------------------------------------------- summary

write_summary() {
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
  {
    echo "### Caravana"
    echo
    echo "| | |"
    echo "| --- | --- |"
    for line in ${summary_lines[@]+"${summary_lines[@]}"}; do echo "$line"; done
    if [ -n "$summary_note" ]; then echo; echo "$summary_note"; fi
  } >> "$GITHUB_STEP_SUMMARY"
}

# A step that ends in a hurry still leaves its summary (and, in preview mode,
# its pull request comment).
exit_with_summary() { preview_finish; write_summary; exit "$1"; }

# --------------------------------------------------------------- preview

deploy_status=""            # set again by track, below
preview_commented=false
preview_url=""
GH_API="${GITHUB_API_URL:-https://api.github.com}"
GH_API="${GH_API%/}"
gh_body="$work/gh.body"
gh_headers="$work/gh.headers"
GH_CODE=""
COMMENT_ID=""
marker="<!-- caravana-preview:$APP_ID -->"
TARGET_SERVICE=""

if [ "$PREVIEW" = true ]; then
  set_output preview-environment "$ENVIRONMENT"
  if [ -z "$GH_TOKEN" ]; then
    notice "The input 'github-token' is empty: the pull request gets no comment."
  fi
fi

# gh_call METHOD PATH-OR-URL [curl args...]: one GitHub API request, the way
# call does it: the token on stdin, the status in GH_CODE, the answer in
# $gh_body and its headers in $gh_headers. A comment is never worth ending the
# step, so nothing here dies.
gh_call() {
  local method="$1" target="$2"
  shift 2
  case "$target" in http://*|https://*) ;; *) target="$GH_API$target" ;; esac
  : > "$gh_body"
  : > "$gh_headers"
  if ! GH_CODE="$(printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN" |
    curl --silent --show-error --max-time 30 --config - \
      -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
      -X "$method" -o "$gh_body" -D "$gh_headers" -w '%{http_code}' "$@" "$target" 2> "$work/gh.err")"; then
    GH_CODE="000"
  fi
}

gh_why() {
  if [ "$GH_CODE" = 000 ]; then head -c 120 "$work/gh.err" | tr '\r\n' '  '; return; fi
  echo "HTTP $GH_CODE: $(jq -r '.message // ""' "$gh_body" 2> /dev/null | head -c 120 | tr '\r\n' '  ')"
}

# find_comment sets COMMENT_ID to the pull request comment that carries this
# app's marker ("" when there is none), following the pages. Returns 1 when
# the comments can't be read.
find_comment() {
  COMMENT_ID=""
  local url="/repos/$GITHUB_REPOSITORY/issues/$PR_NUMBER/comments?per_page=100" pages=0 next
  while [ -n "$url" ] && [ "$pages" -lt 20 ]; do
    gh_call GET "$url"
    [ "$GH_CODE" = 200 ] || return 1
    COMMENT_ID="$(jq -r --arg m "$marker" 'first(.[] | select((.body // "") | contains($m)) | .id) // ""' "$gh_body" 2> /dev/null)" || return 1
    if [ -n "$COMMENT_ID" ]; then return 0; fi
    # Only a next page on the GitHub API we were given is followed: the token goes with it.
    next="$(tr -d '\r' < "$gh_headers" | awk 'tolower($1) == "link:"' | grep -o '<[^>]*>; rel="next"' | head -n 1 | sed 's/^<\(.*\)>;.*$/\1/' || true)"
    case "$next" in "$GH_API"/*) url="$next" ;; *) url="" ;; esac
    pages=$((pages + 1))
  done
  return 0
}

# post_comment TEXT [edit-only]: the one comment of this preview, edited when
# it exists, else created (unless edit-only). A refused call is a warning.
post_comment() {
  [ -n "$GH_TOKEN" ] || return 0
  if [ -z "${GITHUB_REPOSITORY:-}" ]; then
    warning "No pull request comment: GITHUB_REPOSITORY is not set."
    return 0
  fi
  if ! find_comment; then
    warning "No pull request comment: could not read the comments ($(gh_why))."
    return 0
  fi
  jq -n --arg b "$1" '{body: $b}' > "$work/comment.json"
  if [ -n "$COMMENT_ID" ]; then
    gh_call PATCH "/repos/$GITHUB_REPOSITORY/issues/comments/$COMMENT_ID" \
      -H 'Content-Type: application/json' --data-binary "@$work/comment.json"
  elif [ "${2:-}" = edit-only ]; then
    return 0
  else
    gh_call POST "/repos/$GITHUB_REPOSITORY/issues/$PR_NUMBER/comments" \
      -H 'Content-Type: application/json' --data-binary "@$work/comment.json"
  fi
  case "$GH_CODE" in
    2??) echo "Pull request comment written." ;;
    *) warning "The pull request comment was refused ($(gh_why))." ;;
  esac
}

# preview_body STATUS: the comment's text.
preview_body() {
  local address run=""
  if [ -n "$preview_url" ]; then address="[$preview_url]($preview_url)"; else address="none (the preview has no domain)"; fi
  if [ -n "${GITHUB_SERVER_URL:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ] && [ -n "${GITHUB_RUN_ID:-}" ]; then
    run="${GITHUB_SERVER_URL%/}/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
  fi
  echo "$marker"
  echo "### Caravana preview of \`$NAME\`"
  echo
  echo "- **Address:** $address"
  echo "- **Status:** \`$1\`"
  if [ -n "${GITHUB_SHA:-}" ]; then echo "- **Commit:** \`$(printable "${GITHUB_SHA:0:12}" 12)\`"; fi
  if [ -n "$run" ]; then echo "- **Run:** $(printable "$run" 500)"; fi
  if [ -n "$preview_url" ]; then
    echo
    echo "If Caravana asks for a password, sign in as \`team\` with your project's preview password."
  fi
}

# preview_finish comments the outcome of an open (or updated) preview, once.
# A superseded deployment says nothing: the newer one will.
preview_finish() {
  [ "$PREVIEW" = true ] && [ "$PR_MODE" = open ] || return 0
  [ "$preview_commented" = false ] || return 0
  preview_commented=true
  case "$deploy_status" in ''|superseded) return 0 ;; esac
  post_comment "$(preview_body "$deploy_status")"
}

# ensure_preview_environment: pr-<n> exists after this (201, or already there).
ensure_preview_environment() {
  echo "Opening preview environment '$ENVIRONMENT' of project '$PROJECT'."
  call_or_die POST "/v1/projects/$PROJECT/environments" -H 'Content-Type: application/json' \
    --data "$(jq -nc --arg n "$ENVIRONMENT" '{name: $n}')"
  case "$HTTP_CODE" in
    201) ;;
    409)
      if [ "$(error_code)" = environment_exists ]; then
        echo "Environment '$ENVIRONMENT' already exists."
      else
        summary_note="Opening the preview environment was refused (409): $(describe_error)"
        write_summary
        fail_http "opening preview environment '$ENVIRONMENT'"
      fi
      ;;
    *) fail_http "opening preview environment '$ENVIRONMENT'" ;;
  esac
}

# preview_close: the pull request closed. Deletes the preview's app, then its
# environment, and edits the comment; each already gone is fine.
preview_close() {
  echo "Closing preview '$ENVIRONMENT' of project '$PROJECT'."
  set_output mode preview-closed
  add_summary "| Did | closed the preview and removed its app |"
  add_summary "| App | \`$APP_ID\` |"
  # Caravana answers a delete within 95 s (it waits up to 35 s for a deploy of the app to let go, and the copies with
  # volumes take their stop time), past the 60 s every other call gets: the last --max-time is the one curl keeps.
  call_or_die DELETE "/v1/apps/$APP_ID" --max-time 120
  case "$HTTP_CODE" in
    2??) echo "Deleted app '$APP_ID'." ;;
    404) echo "App '$APP_ID' was already gone." ;;
    *) fail_http "deleting preview app '$APP_ID'" ;;
  esac
  call_or_die DELETE "/v1/projects/$PROJECT/environments/$ENVIRONMENT"
  case "$HTTP_CODE" in
    2??) echo "Deleted environment '$ENVIRONMENT'." ;;
    404) echo "Environment '$ENVIRONMENT' was already gone." ;;
    409)
      if [ "$(error_code)" = not_empty ]; then
        notice "Environment '$ENVIRONMENT' stays: another app of project '$PROJECT' still has a preview there. Its own pull request closing removes it."
        summary_note="Environment \`$ENVIRONMENT\` stays: another app still has a preview there."
      else
        fail_http "deleting preview environment '$ENVIRONMENT'"
      fi
      ;;
    *) fail_http "deleting preview environment '$ENVIRONMENT'" ;;
  esac
  post_comment "$(printf '%s\n%s\n' "$marker" "Preview closed and removed.")" edit-only
  write_summary
  exit 0
}

# --------------------------------------------------------- read the app

echo "Caravana app '$APP_ID' at $base"

if [ "$PREVIEW" = true ] && [ "$PR_MODE" = close ]; then
  preview_close
fi

app_exists=false
app_defined=false
revision=""
record="$work/record.json"

read_app() {
  call_or_die GET "/v1/apps/$APP_ID"
  case "$HTTP_CODE" in
    200)
      app_exists=true
      cp "$body" "$record"
      app_defined="$(jq -r '.defined' "$record")"
      revision="$(jq -r '.revision // ""' "$record")"
      if [ "$(jq -r '.stoppedAt // ""' "$record")" != "" ]; then
        die "The app is stopped: start it first (in Caravana's console, or with startApp), then run the step again."
      fi
      ;;
    404)
      app_exists=false
      app_defined=false
      revision=""
      ;;
    *) fail_http "reading app '$APP_ID'" ;;
  esac
}

read_app

# pick_target FILE: FILE holds an App; TARGET_SERVICE becomes its one service
# (or the one named by the 'service' input), the one that gets the image (and,
# in preview mode, the preview's domain).
pick_target() {
  local file="$1" count
  count="$(jq '(.services // []) | length' "$file")"
  if [ "$count" -eq 0 ]; then
    die "The app has no services to put the image '$IMAGE' on: check the input 'definition'."
  fi
  if [ -n "$SERVICE" ]; then
    if [ "$(jq --arg s "$SERVICE" '[.services[] | select(.name == $s)] | length' "$file")" -eq 0 ]; then
      die "The input 'service' ('$SERVICE') is not a service of app '$APP_ID' (it has: $(jq -r '[.services[].name] | join(", ")' "$file"))."
    fi
    TARGET_SERVICE="$SERVICE"
  elif [ "$count" -gt 1 ]; then
    die "App '$APP_ID' has $count services ($(jq -r '[.services[].name] | join(", ")' "$file")): give the input 'service' to say which gets the image."
  else
    TARGET_SERVICE="$(jq -r '.services[0].name' "$file")"
  fi
}

# set_image FILE: the target service of the App in FILE gets the image from
# the 'image' input.
set_image() {
  local file="$1"
  pick_target "$file"
  jq --arg s "$TARGET_SERVICE" --arg image "$IMAGE" \
    '.services |= map(if .name == $s then .image = $image else . end)' "$file" > "$file.new"
  mv "$file.new" "$file"
}

# ------------------------------------------------------- preview: the app

# rewrite_domains FILE: the target service serves only the preview's host (on
# the port of its first domain, else its first port), and no other service
# has a domain.
rewrite_domains() {
  if ! jq --arg s "$TARGET_SERVICE" --arg host "$preview_host" '
      .services |= map(
        if .name == $s then
          ((((.domains // [])[0].port) // ((.ports // [])[0].name)) // "") as $p
          | if $p == "" then error("noport") else .domains = [{host: $host, port: $p}] end
        else del(.domains) end)' "$1" > "$1.new" 2> /dev/null; then
    die "Service '$TARGET_SERVICE' of app '$APP_ID' has no port to serve the preview domain: the input 'preview-domain' needs a service with a port."
  fi
  mv "$1.new" "$1"
}

# preview_domains FILE: the stored preview app is kept as it is, domains
# included, unless it doesn't serve the host the 'preview-domain' input gives.
preview_domains() {
  [ -n "$preview_host" ] || return 0
  local current
  current="$(jq -r --arg s "$TARGET_SERVICE" '[.services[] | select(.name == $s) | (.domains // [])[].host] | join(",")' "$1")"
  if [ "$current" != "$preview_host" ]; then rewrite_domains "$1"; fi
}

# preview_definition makes $work/preview-def.json: the app of the 'preview-from'
# environment as a preview wants it. The image is set later, as for any
# definition. Everything that can be refused is refused here, before the first
# change is made in Caravana.
preview_definition() {
  local source_id="$PROJECT--$PREVIEW_FROM--$NAME" def="$work/preview-def.json" missing unused
  call_or_die GET "/v1/apps/$source_id"
  case "$HTTP_CODE" in
    200) ;;
    404) die "App $NAME has no $PREVIEW_FROM copy to make a preview from ('$source_id' does not exist): the preview is a copy of it." ;;
    *) fail_http "reading app '$source_id'" ;;
  esac
  if [ "$(jq -r '.defined' "$body")" != true ]; then
    die "App $NAME has no $PREVIEW_FROM copy to make a preview from ('$source_id' has no definition yet)."
  fi
  jq '.app' "$body" > "$def"
  pick_target "$def"

  missing="$(jq -r --slurpfile ps "$work/psecrets.json" '
    [.services[].secrets[]? | select(.value == null and .from == null) | .name as $n | select(($ps[0] | has($n)) | not) | $n] | unique | join(", ")' "$def")"
  if [ -n "$missing" ]; then
    die "The input 'preview-secrets' has no value for: $missing. A preview can't read $PREVIEW_FROM's secrets; give each as a NAME=value line."
  fi
  unused="$(jq -r --slurpfile ps "$work/psecrets.json" '
    ([.services[].secrets[]? | select(.value == null and .from == null) | .name]) as $names
    | $ps[0] | keys | map(select(. as $k | $names | index($k) | not)) | join(", ")' "$def")"
  if [ -n "$unused" ]; then
    warning "The input 'preview-secrets' has $unused, which app '$NAME' does not have as a secret without a provider: ignored."
  fi

  jq --arg id "$APP_ID" --slurpfile ps "$work/psecrets.json" '
    .id = $id
    | .services |= map(
        del(.backup)
        | (if .ports then .ports |= map(del(.published)) else . end)
        | (if .secrets then .secrets |= map(if .value == null and .from == null then .value = $ps[0][.name] else . end) else . end))' \
    "$def" > "$def.new"
  mv "$def.new" "$def"
  # Domains: none, or the preview's host on the target service.
  if [ -n "$preview_host" ]; then
    rewrite_domains "$def"
  else
    jq '.services |= map(del(.domains))' "$def" > "$def.new"
    mv "$def.new" "$def"
  fi
  DEFINITION="$def"
}

# ----------------------------------------------------------- the deploy

payload="$work/payload.json"
mode=""            # replace-image | define | redeploy | promote-only | upload-site

# A preview that isn't there yet (or has no definition) is made from the app
# of the 'preview-from' environment; one that is there only gets the image.
if [ "$PREVIEW" = true ] && [ "$app_defined" != true ]; then
  preview_definition
fi

if [ -n "$SITE" ]; then
  # A site is uploaded whole: a new app is made from it, a site app takes it
  # as its new version. Caravana refuses an app that serves something else.
  mode=upload-site
elif [ -n "$PROMOTE" ] && [ -z "$IMAGE" ] && [ -z "$DEFINITION" ]; then
  # Only a promotion: nothing is deployed first, so what runs in the target is
  # exactly what the source's newest healthy deployment pinned. Caravana refuses
  # when that deployment is not healthy.
  mode=promote-only
  [ "$app_exists" = true ] || die "App '$APP_ID' does not exist: there is nothing to promote."
elif [ -n "$IMAGE" ] && [ "$app_defined" = true ]; then
  mode=replace-image
  if [ -n "$DEFINITION" ]; then
    notice "The input 'definition' is ignored: app '$APP_ID' is already defined, so the image goes into the stored app."
  fi
elif [ -n "$DEFINITION" ] && [ "$app_defined" != true ]; then
  mode=define
elif [ -n "$IMAGE" ]; then
  die "App '$APP_ID' has no definition: give 'definition' (or 'image' with a definition file)."
elif [ "$app_defined" = true ]; then
  mode=redeploy
  if [ -n "$DEFINITION" ]; then
    notice "The input 'definition' is ignored: app '$APP_ID' is already defined, so it is redeployed as stored."
  fi
else
  die "App '$APP_ID' has no definition: give 'definition' (or 'image' with a definition file)."
fi

# What this run does, as an output and the summary's first row, so a first
# release ("defined") reads apart from the ones after it.
if [ "$PREVIEW" = true ]; then
  set_output mode preview
  case "$mode" in
    replace-image) add_summary "| Did | deployed the pull request's image into preview \`$ENVIRONMENT\` |" ;;
    define)        add_summary "| Did | opened preview \`$ENVIRONMENT\` from \`$PREVIEW_FROM\` and deployed it |" ;;
  esac
else
  set_output mode "$mode"
  case "$mode" in
    replace-image) add_summary "| Did | deployed a new image into the stored app |" ;;
    define)        add_summary "| Did | defined the app from \`$DEFINITION\` and deployed it |" ;;
    redeploy)      add_summary "| Did | redeployed the app as stored |" ;;
    upload-site)   add_summary "| Did | uploaded the static site \`$SITE\` and deployed it |"
                   if [ -n "$SITE_DOMAIN" ]; then add_summary "| Domain | \`$SITE_DOMAIN\` |"; fi ;;
    promote-only)  add_summary "| Did | promoted only, without deploying first |" ;;
  esac
fi

# build_payload makes $payload for the mode, from the app as just read.
build_payload() {
  case "$mode" in
    replace-image)
      jq '.app' "$record" > "$payload"
      set_image "$payload"
      if [ "$PREVIEW" = true ]; then preview_domains "$payload"; fi
      ;;
    define)
      cp "$DEFINITION" "$payload"
      if [ -n "$IMAGE" ]; then set_image "$payload"; fi
      ;;
  esac
}

# send_deploy POSTs the payload (or an empty body) and leaves the answer in
# HTTP_CODE, $body and $headers.
send_deploy() {
  local path="/v1/apps/$APP_ID/deployments"
  case "$mode" in
    replace-image)
      # Quoted, as getApp's ETag gives it: Caravana refuses a bare revision.
      call_or_die POST "$path" -H 'Content-Type: application/json' -H "If-Match: \"$revision\"" \
        ${origin_args[@]+"${origin_args[@]}"} --data-binary "@$payload"
      ;;
    define)
      call_or_die POST "$path" -H 'Content-Type: application/json' \
        ${origin_args[@]+"${origin_args[@]}"} --data-binary "@$payload"
      ;;
    redeploy)
      call_or_die POST "$path" -H 'Content-Type: application/json' \
        ${origin_args[@]+"${origin_args[@]}"} --data-binary ''
      ;;
    upload-site)
      local query="" condition param
      for param in ${SINGLE_PAGE:+"singlePage=$SINGLE_PAGE"} ${SITE_DESTINATION:+"destination=$SITE_DESTINATION"} ${SITE_DOMAIN:+"domain=$SITE_DOMAIN"}; do
        query="${query:-?}${query:+&}$param"
      done
      # If-Match for an app that exists (quoted, as getApp's ETag gives it),
      # If-None-Match: * for a new one, so a race never replaces another app.
      if [ "$app_exists" = true ]; then condition="If-Match: \"$revision\""; else condition="If-None-Match: *"; fi
      # An upload of 50 MB may take longer than the minute a call has.
      call_or_die PUT "/v1/apps/$APP_ID/site$query" -H "Content-Type: $SITE_TYPE" -H "$condition" \
        ${origin_args[@]+"${origin_args[@]}"} --max-time 600 --data-binary "@$SITE_FILE"
      ;;
  esac
}

if [ "$mode" != promote-only ]; then
  build_payload
  case "$mode" in
    replace-image) echo "Deploying image $IMAGE (the app's other settings stay as stored)." ;;
    define)        echo "App '$APP_ID' has no definition yet; defining it from $DEFINITION." ;;
    redeploy)      echo "No image given: redeploying app '$APP_ID' as stored (tags are looked up again)." ;;
    upload-site)   echo "Uploading the static site $SITE to app '$APP_ID'." ;;
  esac

  if [ "$PREVIEW" = true ]; then
    # What the preview answers at, as the app is about to be deployed.
    preview_url=""
    preview_address="$(jq -r --arg s "$TARGET_SERVICE" '[.services[] | select(.name == $s) | (.domains // [])[0].host // empty] | first // ""' "$payload")"
    if [ -n "$preview_address" ]; then preview_url="https://$preview_address"; fi
    set_output preview-url "$preview_url"
    if [ -n "$preview_url" ]; then add_summary "| Preview address | $preview_url |"; fi
    ensure_preview_environment
  fi

  send_deploy
  if [ "$HTTP_CODE" = 412 ] && [ "$(error_code)" = app_changed ] && [ "$mode" = upload-site ]; then
    echo "The app changed since it was read; reading it again and retrying once."
    read_app
    send_deploy
  elif [ "$HTTP_CODE" = 409 ] && [ "$(error_code)" = app_exists ] && [ "$mode" = upload-site ]; then
    # Another writer made the app between the read and the upload: it exists
    # now, so the second try sends its revision.
    echo "The app was made since it was read; reading it again and retrying once."
    read_app
    send_deploy
  elif [ "$HTTP_CODE" = 412 ] && [ "$(error_code)" = app_changed ] && [ "$mode" = replace-image ]; then
    echo "The app changed since it was read; reading it again and retrying once."
    read_app
    if [ "$app_defined" != true ]; then
      die "App '$APP_ID' has no definition any more: give 'definition' (or 'image' with a definition file)."
    fi
    build_payload
    send_deploy
  fi
  [ "$HTTP_CODE" = 202 ] || refused "The deploy" "deploying app '$APP_ID'"
fi

# --------------------------------------------------------- follow it

# Warnings count on success too (a dropped secret, a changed meaning).
print_warnings() {
  jq -r '.warnings[]? | "::warning::" + (((.field // "") | if . == "" then "" else . + ": " end) + .message | gsub("[\r\n]+"; " "))' "$body"
}

# track reads the 202 answer in $body and $headers and sets deploy_id,
# deploy_url (a path on the same host as the url input) and deploy_status.
deploy_id=""
deploy_url=""
deploy_status=""
track() {
  deploy_id="$(jq -r '.id // ""' "$body")"
  deploy_status="$(jq -r '.status // ""' "$body")"
  deploy_url="$(location_of)"
  case "$deploy_url" in
    http://*|https://*) deploy_url="/${deploy_url#*://*/}" ;;
  esac
  if [ -z "$deploy_id" ] && [ -n "$deploy_url" ]; then deploy_id="${deploy_url##*/}"; fi
  [ -n "$deploy_id" ] || die "Caravana answered 202 without a deployment ID."
  if [ -z "$deploy_url" ]; then deploy_url="/v1/apps/$APP_ID/deployments/$deploy_id"; fi
}

is_final() {
  case "$1" in healthy|failed|reverted|superseded) return 0 ;; esac
  return 1
}

# wait_final: polls deploy_url until its status is final or the deadline
# passes. The final answer is left in $body. Returns 1 on a timeout.
wait_final() {
  local deadline=$((SECONDS + TIMEOUT)) last="" got
  if is_final "$deploy_status"; then return 0; fi
  while :; do
    call GET "$deploy_url"
    got="$HTTP_CODE"
    case "$got" in
      200)
        deploy_status="$(jq -r '.status' "$body")"
        if [ "$deploy_status" != "$last" ]; then echo "Status: $deploy_status"; last="$deploy_status"; fi
        if is_final "$deploy_status"; then return 0; fi
        ;;
      000) warning "Could not read the deployment; trying again." ;;
      5??) warning "Caravana answered $got reading the deployment; trying again." ;;
      *) fail_http "reading deployment $deploy_id" ;;
    esac
    if [ "$SECONDS" -ge "$deadline" ]; then return 1; fi
    sleep "$POLL_SECONDS"
  done
}

describe_wait() {
  if [ $((TIMEOUT % 60)) -eq 0 ]; then echo "$((TIMEOUT / 60)) minutes"; else echo "$TIMEOUT seconds"; fi
}

# ------------------------------------------------------------- summary

# summary_lines, summary_note, add_summary, write_summary and
# exit_with_summary are set up before the app is read, above.

# digests_of: the answer's pinned images, one per line.
digests_of() { jq -r '(.digests // {}) | to_entries[] | "\(.key): \(.value)"' "$body" 2> /dev/null || true; }

summary_digests() {
  local d
  while IFS= read -r d; do
    if [ -n "$d" ]; then add_summary "| Image | \`$d\` |"; fi
  done < <(digests_of)
}

origin_summary() {
  if [ -n "${GITHUB_SHA:-}" ]; then add_summary "| Commit | \`$(printable "${GITHUB_SHA:0:12}" 12)\` |"; fi
}

# --------------------------------------------------------- first deploy

if [ "$mode" != promote-only ]; then
  track
  set_output deployment-id "$deploy_id"
  echo "Deployment started: $deploy_id"

  if [ "$WAIT" = false ]; then
    set_output status "$deploy_status"
    set_output job-version "$(jq -r '.jobVersion // ""' "$body")"
    echo "Not waiting (wait is false). Follow it at $base$deploy_url"
    add_summary "| Status | \`$deploy_status\` (not waited for) |"
    add_summary "| Deployment | \`$deploy_id\` |"
    add_summary "| App | \`$APP_ID\` |"
    write_summary
    exit 0
  fi

  echo "Waiting for the rollout (up to $(describe_wait))."
  if ! wait_final; then
    set_output status "$deploy_status"
    error "The deployment $deploy_id was still '$deploy_status' after $(describe_wait); giving up waiting. Caravana goes on with it."
    add_summary "| Status | \`$deploy_status\` |"
    add_summary "| Deployment | \`$deploy_id\` |"
    summary_note="The deployment was still \`$deploy_status\` after $(describe_wait). Caravana goes on with it."
    exit_with_summary 1
  fi

  set_output status "$deploy_status"
  set_output job-version "$(jq -r '.jobVersion // ""' "$body")"
  print_warnings
  add_summary "| App | \`$APP_ID\` |"
  add_summary "| Status | \`$deploy_status\` |"
  add_summary "| Deployment | \`$deploy_id\` |"
  add_summary "| Nomad job version | \`$(jq -r '.jobVersion // "unknown"' "$body")\` |"
  summary_digests
  origin_summary
  reason="$(jq -r '.error // ""' "$body")"

  case "$deploy_status" in
    healthy) echo "Healthy: job version $(jq -r '.jobVersion // "unknown"' "$body")" ;;
    superseded)
      if [ "$FAIL_ON_SUPERSEDED" = true ]; then
        error "The deployment $deploy_id was superseded by a newer deploy: ${reason:-no reason given}"
        summary_note="The deployment was superseded by a newer deploy: ${reason:-no reason given}"
        exit_with_summary 1
      fi
      notice "The deployment $deploy_id was superseded by a newer deploy; that one is what runs. (fail-on-superseded is false.)"
      if [ -n "$PROMOTE" ]; then
        warning "Not promoting to '$PROMOTE': this deployment was superseded."
      fi
      exit_with_summary 0
      ;;
    *)
      error "The deploy ended '$deploy_status': ${reason:-no reason given}"
      summary_note="The deploy ended \`$deploy_status\`: ${reason:-no reason given}"
      exit_with_summary 1
      ;;
  esac
fi

# ------------------------------------------------------------- promote

if [ -n "$PROMOTE" ]; then
  if [ "$mode" = promote-only ]; then add_summary "| App | \`$APP_ID\` |"; fi
  echo "Promoting app '$APP_ID' to environment '$PROMOTE'."
  call_or_die POST "/v1/apps/$APP_ID/promote" -H 'Content-Type: application/json' \
    ${origin_args[@]+"${origin_args[@]}"} --data "$(jq -nc --arg to "$PROMOTE" '{to: $to}')"
  if [ "$HTTP_CODE" != 202 ]; then
    refused "Promoting to \`$PROMOTE\`" "promoting app '$APP_ID' to '$PROMOTE'"
  fi
  track
  set_output promotion-id "$deploy_id"
  echo "Promotion started: deployment $deploy_id"
  if ! wait_final; then
    set_output promotion-status "$deploy_status"
    error "The promotion $deploy_id was still '$deploy_status' after $(describe_wait); giving up waiting. Caravana goes on with it."
    add_summary "| Promotion to $PROMOTE | \`$deploy_status\` |"
    add_summary "| Promotion deployment | \`$deploy_id\` |"
    summary_note="The promotion was still \`$deploy_status\` after $(describe_wait). Caravana goes on with it."
    exit_with_summary 1
  fi
  set_output promotion-status "$deploy_status"
  print_warnings
  add_summary "| Promotion to $PROMOTE | \`$deploy_status\` |"
  add_summary "| Promotion deployment | \`$deploy_id\` |"
  add_summary "| Promoted app | \`$(jq -r '.appId // ""' "$body")\` |"
  add_summary "| Promotion Nomad job version | \`$(jq -r '.jobVersion // "unknown"' "$body")\` |"
  reason="$(jq -r '.error // ""' "$body")"
  case "$deploy_status" in
    healthy)
      echo "Promotion healthy: job version $(jq -r '.jobVersion // "unknown"' "$body")"
      if [ "$mode" = promote-only ]; then
        summary_note="Promoted the newest healthy deployment of $APP_ID to $PROMOTE."
      fi
      ;;
    superseded)
      if [ "$FAIL_ON_SUPERSEDED" = true ]; then
        error "The promotion $deploy_id was superseded by a newer deploy: ${reason:-no reason given}"
        summary_note="The promotion was superseded by a newer deploy: ${reason:-no reason given}"
        exit_with_summary 1
      fi
      notice "The promotion $deploy_id was superseded by a newer deploy. (fail-on-superseded is false.)"
      ;;
    *)
      error "The promotion ended '$deploy_status': ${reason:-no reason given}"
      summary_note="The promotion to \`$PROMOTE\` ended \`$deploy_status\`: ${reason:-no reason given}"
      exit_with_summary 1
      ;;
  esac
fi

preview_finish
write_summary

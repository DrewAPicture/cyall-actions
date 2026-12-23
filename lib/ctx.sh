#!/usr/bin/env bash
# Shared logic for the get and list actions. Each action's action.yml runs
#   "$GITHUB_ACTION_PATH/../lib/ctx.sh" get|list
# with its inputs passed in as CTX_* environment variables, never through
# ${{ }} in the script, so input text can't become shell code.
#
# Writes step outputs to $GITHUB_OUTPUT. Never prints a response body or the
# API key.

set -euo pipefail

MAX_OUTPUT_BYTES=65536
CURL_MAX_BYTES=104857600

tmp=$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/ctx.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

# --- output and annotation helpers ------------------------------------------

# Escape text for a workflow command (::error:: and friends), so a value can't
# end the annotation early or start a command of its own on a new line.
escape_cmd() {
  local s=$1
  s=${s//'%'/'%25'}
  s=${s//$'\r'/'%0D'}
  s=${s//$'\n'/'%0A'}
  printf '%s' "$s"
}

# A plain log line. Escaped like an annotation, so a key or a server value
# with a newline in it can't start a workflow command on a line of its own.
info() { printf '%s\n' "$(escape_cmd "$1")"; }
notice() { echo "::notice::$(escape_cmd "$1")"; }
warning() { echo "::warning::$(escape_cmd "$1")"; }

# Set a step output. Values can hold any text, newlines included, so each one
# uses a random delimiter that can't appear in it.
set_output() {
  local name=$1 value=$2 delim
  delim="ctx_$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  {
    printf '%s<<%s\n' "$name" "$delim"
    printf '%s\n' "$value"
    printf '%s\n' "$delim"
  } >>"$GITHUB_OUTPUT"
}

# A mistake in the workflow (a bad input): always fails, whatever on-error says.
config_error() {
  echo "::error::$(escape_cmd "$1")"
  exit 1
}

# A request that didn't work: fails or warns, as on-error says.
request_error() {
  set_output ok false
  if [[ $CTX_ON_ERROR == fail ]]; then
    echo "::error::$(escape_cmd "$1")"
    exit 1
  fi
  warning "$1"
  exit 0
}

# --- input checks -------------------------------------------------------------

check_bool() {
  [[ $2 == true || $2 == false ]] || config_error "$1 must be true or false, not '$2'."
}

# check_int NAME VALUE MIN: VALUE must be a whole number >= MIN. Sets INT to
# it without leading zeros (which bash arithmetic would read as octal).
check_int() {
  if [[ ! $2 =~ ^[0-9]{1,9}$ ]] || ((10#$2 < $3)); then
    config_error "$1 must be a whole number of at least $3, not '$2'."
  fi
  INT=$((10#$2))
}

check_common() {
  command -v curl >/dev/null || config_error "curl is not installed on this runner."
  command -v jq >/dev/null || config_error "jq is not installed on this runner."

  CTX_ON_ERROR=${CTX_ON_ERROR:-warn}
  [[ $CTX_ON_ERROR == warn || $CTX_ON_ERROR == fail ]] ||
    { CTX_ON_ERROR=fail; config_error "on-error must be warn or fail."; }
  CTX_RETRIES=${CTX_RETRIES:-3}
  check_int retries "$CTX_RETRIES" 0
  CTX_RETRIES=$INT
  ((CTX_RETRIES <= 10)) || config_error "retries can be at most 10."

  CTX_HOST=${CTX_HOST:-https://contextyall.dev}
  CTX_HOST=${CTX_HOST%/}
  # The key goes in a header, so only send it over plain HTTP to this machine.
  if [[ ! $CTX_HOST =~ ^https://[^/?#@[:space:]]+$ &&
    ! $CTX_HOST =~ ^http://(localhost|127\.0\.0\.1|\[::1\])(:[0-9]+)?$ ]]; then
    config_error "host must be an https:// URL with no path (plain http:// only for localhost)."
  fi
}

# --- HTTP -----------------------------------------------------------------------

# Percent-encode each /-separated segment of an entry key, keeping the slashes.
# Dots are encoded too, and request() passes --path-as-is: some curl builds
# decode %2E and would otherwise resolve a "." or ".." segment and read a
# different path (a/../roadmap would read roadmap).
encode_key() {
  jq -rn --arg k "$1" '$k | split("/") | map(@uri | gsub("\\."; "%2E")) | join("/")'
}

encode_query() {
  jq -rn --arg v "$1" '$v | @uri'
}

# request PATH: GET $CTX_HOST$PATH with the key. Sets STATUS (the HTTP status,
# or 000 when the server couldn't be reached), and leaves the body in
# $tmp/body and the headers in $tmp/headers. Retries network errors, 429 and
# 5xx with backoff.
request() {
  local path=$1 attempt=0 wait
  # The key goes through a file, never on curl's command line, where other
  # processes on the runner could see it.
  if [[ ! -f $tmp/auth ]]; then
    (umask 077 && printf 'Authorization: Bearer %s\n' "$CTX_API_KEY" >"$tmp/auth")
  fi
  while :; do
    STATUS=$(curl -sS --proto '=https,http' --connect-timeout 10 --max-time 60 \
      --path-as-is --max-filesize "$CURL_MAX_BYTES" \
      -H @"$tmp/auth" -H 'Accept: */*' -H 'User-Agent: cyall-actions' \
      -o "$tmp/body" -D "$tmp/headers" -w '%{http_code}' \
      "$CTX_HOST$path" 2>"$tmp/curl-err") || STATUS=000
    if [[ $STATUS != 000 && $STATUS != 429 && $STATUS != 5* ]] || ((attempt >= CTX_RETRIES)); then
      return 0
    fi
    attempt=$((attempt + 1))
    wait=$((1 << (attempt - 1)))
    if [[ $STATUS == 429 ]]; then
      local ra
      ra=$(header retry-after)
      # At most two digits: a longer number could wrap around in bash
      # arithmetic and pass the check, then sleep for hours.
      if [[ $ra =~ ^[0-9]{1,2}$ ]] && ((10#$ra <= 30)); then wait=$((10#$ra)); fi
    fi
    echo "Request got ${STATUS/#000/no response}; retrying in ${wait}s ($attempt of $CTX_RETRIES)."
    sleep "$wait"
  done
}

# The value of a response header, by lower-case name.
header() {
  awk -v name="$1" '{ line = $0; sub(/\r$/, "", line); i = index(line, ":") }
    i > 0 && tolower(substr(line, 1, i - 1)) == name { v = substr(line, i + 1); sub(/^[ \t]+/, "", v); val = v }
    END { printf "%s", val }' "$tmp/headers"
}

# The API's error code from a JSON error body, if it looks like one.
api_error() {
  local code
  code=$(jq -r 'if type == "object" and (.error | type) == "string" then .error else empty end' "$tmp/body" 2>/dev/null || true)
  [[ $code =~ ^[a-z_]{1,40}$ ]] && printf '%s' "$code"
}

# A message for a status that isn't handled where the request was made.
fail_status() {
  local what=$1 code
  code=$(api_error || true)
  case $STATUS in
  000)
    local reason
    reason=$(tr -d '\r' <"$tmp/curl-err" | head -n 1)
    request_error "Couldn't reach $CTX_HOST to $what: ${reason:-no response}."
    ;;
  401) request_error "The API key was refused (${code:-401}): it's invalid or has been revoked." ;;
  403) request_error "The API key can't read entries (${code:-403}). Use a key with r or rw access." ;;
  429) request_error "Rate limited while trying to $what, still after $CTX_RETRIES retries." ;;
  5*) request_error "The server failed to $what (HTTP $STATUS${code:+, $code}), still after $CTX_RETRIES retries." ;;
  *) request_error "Couldn't $what: HTTP $STATUS${code:+ ($code)}." ;;
  esac
}

# --- shared setup ---------------------------------------------------------------

# Checks the key and settles the project. Exits (through request_error) when
# the key is missing, refused or for another project.
resolve_project() {
  # Trim surrounding whitespace, such as the newline a pasted secret often
  # ends with. A key that is only whitespace counts as empty.
  CTX_API_KEY=${CTX_API_KEY:-}
  CTX_API_KEY=${CTX_API_KEY#"${CTX_API_KEY%%[![:space:]]*}"}
  CTX_API_KEY=${CTX_API_KEY%"${CTX_API_KEY##*[![:space:]]}"}
  if [[ -z $CTX_API_KEY ]]; then
    set_output skipped true
    set_output ok false
    if [[ $CTX_ON_ERROR == fail ]]; then
      echo "::error::api-key is empty. On a pull request from a fork, secrets aren't available."
      exit 1
    fi
    notice "Skipped: api-key is empty. On a pull request from a fork, secrets aren't available."
    exit 0
  fi
  # Mask each line on its own: one ::add-mask:: for a key with a newline in
  # it would end at the newline and print the rest of the key.
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    if [[ -n $line ]]; then echo "::add-mask::$(escape_cmd "$line")"; fi
  done <<<"$CTX_API_KEY"

  request /v1/whoami
  if [[ $STATUS == 200 ]]; then
    local key_project
    key_project=$(jq -r '.project // empty' "$tmp/body" 2>/dev/null || true)
    if [[ -n ${CTX_PROJECT:-} && -n $key_project && $key_project != "$CTX_PROJECT" ]]; then
      request_error "This API key belongs to a different project than '$CTX_PROJECT'."
    fi
    if [[ -z ${CTX_PROJECT:-} ]]; then
      [[ -n $key_project ]] || request_error "The server's /v1/whoami answer has no project. Set the project input."
      CTX_PROJECT=$key_project
    fi
    if ! jq -e '(.scopes // []) | index("entries:read")' "$tmp/body" >/dev/null 2>&1; then
      request_error "The API key can't read entries. Use a key with r or rw access."
    fi
  elif [[ $STATUS == 404 && -n ${CTX_PROJECT:-} ]]; then
    # A server older than ContextY'all 1.1.0 has no /v1/whoami. It answers a
    # key for another project with the same 404 not_found as a missing entry,
    # so check the project with a one-entry list first.
    request "/v1/projects/$(encode_query "$CTX_PROJECT")/entries?limit=1"
    if [[ $STATUS == 404 ]]; then
      request_error "This API key doesn't belong to project '$CTX_PROJECT'."
    elif [[ $STATUS != 200 ]]; then
      fail_status "check the project"
    fi
  elif [[ $STATUS == 404 ]]; then
    request_error "This server has no /v1/whoami (it's older than ContextY'all 1.1.0), so set the project input."
  else
    fail_status "check the API key"
  fi
  set_output project "$CTX_PROJECT"
  PROJECT_PATH="/v1/projects/$(encode_query "$CTX_PROJECT")"
}

# --- get --------------------------------------------------------------------------

cmd_get() {
  set_output ok false
  set_output found false
  check_common
  CTX_META=${CTX_META:-false}
  CTX_REQUIRE=${CTX_REQUIRE:-false}
  check_bool meta "$CTX_META"
  check_bool require "$CTX_REQUIRE"
  [[ -n ${CTX_KEY:-} ]] || config_error "key is required."
  resolve_project

  local path
  path="$PROJECT_PATH/entries/$(encode_key "$CTX_KEY")"
  if [[ $CTX_META == true ]]; then path+="?meta=1"; fi
  request "$path"

  case $STATUS in
  200) ;;
  404)
    if [[ $(api_error || true) == not_found ]]; then
      if [[ $CTX_REQUIRE == true ]]; then
        request_error "Entry '$CTX_KEY' was not found in project '$CTX_PROJECT'."
      fi
      info "Entry '$CTX_KEY' was not found."
      set_output ok true
      return 0
    fi
    fail_status "read '$CTX_KEY'"
    ;;
  400) request_error "'$CTX_KEY' isn't a valid entry key." ;;
  *) fail_status "read '$CTX_KEY'" ;;
  esac

  local size content_type
  size=$(wc -c <"$tmp/body" | tr -d ' ')
  content_type=$(header content-type)
  set_output found true
  set_output etag "$(header etag)"
  set_output content-type "$content_type"
  set_output size "$size"

  if [[ -n ${CTX_SELECT:-} ]]; then
    local selected
    # jq's error text can quote the body, so it's never printed. The filter
    # runs without the API key in its environment, out of reach of $ENV.
    if ! selected=$(env -u CTX_API_KEY jq -r "[$CTX_SELECT] | if length == 1 then (.[0] | if type == \"string\" then . else tojson end) else tojson end" "$tmp/body" 2>/dev/null); then
      request_error "select failed on '$CTX_KEY': the body isn't JSON, the filter is invalid, or it failed on this body."
    fi
    if ((${#selected} > MAX_OUTPUT_BYTES)); then
      warning "The select result is over $MAX_OUTPUT_BYTES bytes, so the selected output was left empty."
    else
      set_output selected "$selected"
    fi
  fi

  if [[ -n ${CTX_TO_FILE:-} ]]; then
    mkdir -p "$(dirname -- "$CTX_TO_FILE")"
    cp "$tmp/body" "$CTX_TO_FILE"
    set_output path "$CTX_TO_FILE"
  elif ((size > MAX_OUTPUT_BYTES)); then
    warning "Entry '$CTX_KEY' is $size bytes, over the $MAX_OUTPUT_BYTES-byte limit for the value output. Use to-file."
  else
    set_output value "$(cat "$tmp/body")"
  fi

  info "Read '$CTX_KEY' ($size bytes, $content_type)."
  set_output ok true
}

# --- list -------------------------------------------------------------------------

cmd_list() {
  set_output ok false
  set_output count 0
  set_output keys '[]'
  check_common
  CTX_LIMIT=${CTX_LIMIT:-100}
  CTX_ALL=${CTX_ALL:-false}
  CTX_MAX_ITEMS=${CTX_MAX_ITEMS:-1000}
  check_int limit "$CTX_LIMIT" 1
  CTX_LIMIT=$INT
  ((CTX_LIMIT <= 1000)) || config_error "limit can be at most 1000."
  check_bool all "$CTX_ALL"
  check_int max-items "$CTX_MAX_ITEMS" 1
  CTX_MAX_ITEMS=$INT
  resolve_project

  local after=${CTX_AFTER:-} next="" page_limit count=0 base
  base="$PROJECT_PATH/entries?prefix=$(encode_query "${CTX_PREFIX:-}")"
  echo '[]' >"$tmp/all"

  while :; do
    page_limit=$((CTX_MAX_ITEMS - count))
    if ((page_limit > CTX_LIMIT)); then page_limit=$CTX_LIMIT; fi
    local path="$base&limit=$page_limit"
    if [[ -n $after ]]; then path+="&after=$(encode_query "$after")"; fi
    request "$path"
    [[ $STATUS == 200 ]] || fail_status "list entries"
    if ! jq -e '(.entries | type) == "array"' "$tmp/body" >/dev/null 2>&1; then
      request_error "The server's list answer isn't the expected JSON."
    fi

    jq -s '.[0] + .[1].entries' "$tmp/all" "$tmp/body" >"$tmp/all.new"
    mv "$tmp/all.new" "$tmp/all"
    local before=$count
    count=$(jq 'length' "$tmp/all")
    next=$(jq -r '.next // empty' "$tmp/body")

    [[ -n $next && $CTX_ALL == true ]] || break
    # A page that adds nothing but still points to a next page would loop
    # forever (max-items only stops a list that grows).
    if ((count == before)); then
      request_error "The server's list answer has no entries but says there are more; stopped to avoid looping."
    fi
    if ((count >= CTX_MAX_ITEMS)); then
      warning "Stopped at max-items ($CTX_MAX_ITEMS); there are more entries. Continue after the next output."
      break
    fi
    after=$next
  done

  local keys
  keys=$(jq -c 'map(.key)' "$tmp/all")
  set_output count "$count"
  set_output next "$next"
  if ((${#keys} > MAX_OUTPUT_BYTES)); then
    warning "The key list is over $MAX_OUTPUT_BYTES bytes, so the keys output was left empty. Use to-file."
    set_output keys ''
  else
    set_output keys "$keys"
  fi
  if [[ -n ${CTX_TO_FILE:-} ]]; then
    mkdir -p "$(dirname -- "$CTX_TO_FILE")"
    cp "$tmp/all" "$CTX_TO_FILE"
    set_output path "$CTX_TO_FILE"
  fi

  local summary="Listed $count entries"
  if [[ -n ${CTX_PREFIX:-} ]]; then summary+=" under '$CTX_PREFIX'"; fi
  if [[ -n $next ]]; then summary+=" (more after '$next')"; fi
  info "$summary."
  set_output ok true
}

# --- main -------------------------------------------------------------------------

[[ -n ${GITHUB_OUTPUT:-} ]] || { echo "GITHUB_OUTPUT isn't set; run this from a GitHub Actions step." >&2; exit 1; }

case ${1:-} in
get) cmd_get ;;
list) cmd_list ;;
*)
  echo "usage: ctx.sh get|list" >&2
  exit 2
  ;;
esac

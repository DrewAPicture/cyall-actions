#!/usr/bin/env bash
# Runs lib/ctx.sh against test/mock-server.mjs and checks its outputs and exit
# codes. Needs bash, curl, jq and Node. Run from anywhere:
#
#   test/run.sh

set -uo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
pids=()
cleanup() {
  for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done
  rm -rf "$work"
}
trap cleanup EXIT

# start_mock VAR [ENV=value ...]: starts a mock server and sets VAR to its URL.
start_mock() {
  local var=$1 log=$work/mock-$1.port
  shift
  : >"$log"
  env "$@" node "$root/test/mock-server.mjs" >"$log" 2>"$work/mock-$var.err" </dev/null &
  pids+=($!)
  for _ in $(seq 50); do
    [[ -s $log ]] && break
    sleep 0.1
  done
  [[ -s $log ]] || { echo "mock server didn't start:" >&2; cat "$work/mock-$var.err" >&2; exit 1; }
  printf -v "$var" 'http://127.0.0.1:%s' "$(head -n 1 "$log")"
}

start_mock HOST
start_mock OLD_HOST MOCK_NO_WHOAMI=1

pass=0
fail=0
out_file=""
log_file=""
code=0

# run CMD [VAR=value ...]: runs ctx.sh CMD with a clean CTX_* environment.
run() {
  local cmd=$1
  shift
  out_file=$work/out.$((pass + fail))
  log_file=$work/log.$((pass + fail))
  : >"$out_file"
  env -i PATH="$PATH" HOME="$HOME" GITHUB_OUTPUT="$out_file" \
    CTX_HOST="$HOST" CTX_RETRIES=2 "$@" \
    bash "$root/lib/ctx.sh" "$cmd" >"$log_file" 2>&1
  code=$?
}

# out NAME: the last value written for a step output.
out() {
  awk -v name="$1" '
    !inval && index($0, name "<<") == 1 { delim = substr($0, length(name) + 3); inval = 1; v = ""; first = 1; next }
    inval && $0 == delim { inval = 0; val = v; found = 1; next }
    inval { v = first ? $0 : v "\n" $0; first = 0 }
    END { printf "%s", val }' "$out_file"
}

check() {
  local desc=$1 got=$2 want=$3
  if [[ $got == "$want" ]]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: $desc"
    echo "  want: $want"
    echo "  got:  $got"
    sed 's/^/  log: /' "$log_file"
  fi
}

check_log() {
  local desc=$1 pattern=$2
  if grep -qE -- "$pattern" "$log_file"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL: $desc (log has no match for /$pattern/)"
    sed 's/^/  log: /' "$log_file"
  fi
}

check_no_log() {
  local desc=$1 pattern=$2
  if grep -qE -- "$pattern" "$log_file"; then
    fail=$((fail + 1))
    echo "FAIL: $desc (log matches /$pattern/)"
    sed 's/^/  log: /' "$log_file"
  else
    pass=$((pass + 1))
  fi
}

# --- get ------------------------------------------------------------------------

run get CTX_API_KEY=key-r CTX_KEY=roadmap
check "get: exit" "$code" 0
check "get: ok" "$(out ok)" true
check "get: found" "$(out found)" true
check "get: project from whoami" "$(out project)" demo
check "get: value" "$(out value)" $'# Roadmap\n\n- Ship get and list'
check "get: etag" "$(out etag)" '"1-v1"'
check "get: content-type" "$(out content-type)" 'text/markdown; charset=utf-8'
check_log "get: key is masked" '^::add-mask::key-r$'

run get CTX_API_KEY=key-r CTX_PROJECT=demo CTX_KEY=prs/2 CTX_SELECT=.status
check "get select: string result is raw" "$(out selected)" merged
run get CTX_API_KEY=key-r CTX_KEY=prs/2 CTX_SELECT=.labels
check "get select: non-string is JSON" "$(out selected)" '["ci"]'
run get CTX_API_KEY=key-r CTX_KEY=roadmap CTX_SELECT=.status
check "get select on text: exit" "$code" 0
check "get select on text: ok" "$(out ok)" false
check_log "get select on text: warns" '^::warning::select failed'
check_no_log "get select on text: body not in the warning" 'Roadmap|Ship get'
run get CTX_API_KEY=key-r CTX_KEY=prs/2 'CTX_SELECT=.status | tonumber'
check "get select error: ok" "$(out ok)" false
check_no_log "get select error: jq's quote of the body not printed" 'merged'

run get CTX_API_KEY=key-r CTX_KEY=prs/3 CTX_META=true CTX_SELECT=.version
check "get meta: version" "$(out selected)" 1

run get CTX_API_KEY=key-r "CTX_KEY=spaced key/50% off"
check "get: key with spaces and %" "$(out value)" '"quoted string"'

# shellcheck disable=SC2016 # a jq expression, not a shell one
run get CTX_API_KEY=key-r CTX_KEY=prs/1 'CTX_SELECT=$ENV.CTX_API_KEY'
check "get select: no API key in \$ENV" "$(out selected)" null
run get CTX_API_KEY=key-r $'CTX_KEY=missing\n::warning::injected'
check_no_log "get: key with a newline can't start a command" '^::warning::injected'
run get $'CTX_API_KEY=part-one\npart-two' CTX_KEY=roadmap
check_log "multi-line key: first line masked" '^::add-mask::part-one$'
check_log "multi-line key: second line masked" '^::add-mask::part-two$'
check_no_log "multi-line key: never printed unmasked" '^part-two'
run get $'CTX_API_KEY=  key-r\r\n' CTX_KEY=roadmap
check "key with surrounding whitespace: trimmed" "$(out found)" true
check_log "key with surrounding whitespace: trimmed mask" '^::add-mask::key-r$'
run get $'CTX_API_KEY= \n\t' CTX_KEY=roadmap
check "whitespace-only key: skipped" "$(out skipped)" true
run get CTX_API_KEY=pct%0Akey CTX_KEY=roadmap
check_log "key with %: mask escaped" '^::add-mask::pct%250Akey$'

run get CTX_API_KEY=key-r CTX_KEY=prs/../roadmap
check "get dot segments: not resolved by curl" "$(out found)" false
run get CTX_API_KEY=key-r CTX_KEY=dots/.
check "get dot segment key: read as is" "$(out value)" "dot ok"

run get CTX_API_KEY=key-r CTX_KEY=notes
check "get: body with a workflow command" "$(out value)" $'::error::not a real error\nsecond line'
check_no_log "get: body never printed" 'not a real error'

run get CTX_API_KEY=key-r CTX_KEY=roadmap CTX_TO_FILE="$work/files/sub/roadmap.md"
check "get to-file: path" "$(out path)" "$work/files/sub/roadmap.md"
check "get to-file: contents" "$(cat "$work/files/sub/roadmap.md")" $'# Roadmap\n\n- Ship get and list'
check "get to-file: no value" "$(out value)" ""

run get CTX_API_KEY=key-r CTX_KEY=big
check "get big: ok" "$(out ok)" true
check "get big: no value" "$(out value)" ""
check "get big: size" "$(out size)" 70000
check_log "get big: warns" '^::warning::.*Use to-file'

run get CTX_API_KEY=key-r CTX_KEY=missing
check "get missing: exit" "$code" 0
check "get missing: ok" "$(out ok)" true
check "get missing: found" "$(out found)" false
run get CTX_API_KEY=key-r CTX_KEY=missing CTX_REQUIRE=true
check "get missing+require: ok" "$(out ok)" false
check_log "get missing+require: warns" '^::warning::Entry .missing. was not found'
run get CTX_API_KEY=key-r CTX_KEY=missing CTX_REQUIRE=true CTX_ON_ERROR=fail
check "get missing+require+fail: exit" "$code" 1
check_log "get missing+require+fail: error" '^::error::Entry'

run get CTX_API_KEY=key-r CTX_KEY=flaky
check "get retries 503: value" "$(out value)" "flaky ok"
check_log "get retries 503: logged" 'retrying in 1s'
run get CTX_API_KEY=key-r CTX_KEY=limited
check "get retries 429: value" "$(out value)" "limited ok"
run get CTX_API_KEY=key-r CTX_KEY=hugewait CTX_RETRIES=1
check "get huge Retry-After: value" "$(out value)" "hugewait ok"
check_log "get huge Retry-After: ignored" 'retrying in 1s'
run get CTX_API_KEY=key-r CTX_KEY=broken CTX_RETRIES=1
check "get 500: ok" "$(out ok)" false
check_log "get 500: warns" '^::warning::The server failed'
run get CTX_API_KEY=key-r CTX_KEY=broken CTX_RETRIES=0 CTX_ON_ERROR=fail
check "get 500+fail: exit" "$code" 1

# --- keys, projects, hosts ------------------------------------------------------

run get CTX_API_KEY= CTX_KEY=roadmap
check "empty key: exit" "$code" 0
check "empty key: skipped" "$(out skipped)" true
check "empty key: ok" "$(out ok)" false
check_log "empty key: notice" '^::notice::Skipped'
run get CTX_API_KEY= CTX_KEY=roadmap CTX_ON_ERROR=fail
check "empty key+fail: exit" "$code" 1

run get CTX_API_KEY=nope CTX_KEY=roadmap CTX_ON_ERROR=fail
check "bad key: exit" "$code" 1
check_log "bad key: message" 'invalid or has been revoked'

run get CTX_API_KEY=key-w CTX_KEY=roadmap
check "write-only key: ok" "$(out ok)" false
check_log "write-only key: message" "can't read entries"

run get CTX_API_KEY=key-other CTX_PROJECT=demo CTX_KEY=roadmap
check "other project: ok" "$(out ok)" false
check_log "other project: message" 'different project than .demo.'
check_no_log "other project: key's project not printed" "project than 'demo'.*other|'other'"

run get CTX_API_KEY=key-r CTX_KEY=roadmap CTX_HOST="$OLD_HOST"
check "old server, no project: ok" "$(out ok)" false
check_log "old server, no project: message" 'set the project input'
run get CTX_API_KEY=key-r CTX_PROJECT=demo CTX_KEY=roadmap CTX_HOST="$OLD_HOST"
check "old server with project: found" "$(out found)" true
run get CTX_API_KEY=key-other CTX_PROJECT=demo CTX_KEY=roadmap CTX_HOST="$OLD_HOST"
check "old server, other project: ok" "$(out ok)" false
check "old server, other project: not reported as missing" "$(out found)" false
check_log "old server, other project: message" "doesn't belong to project 'demo'"
run list CTX_API_KEY=key-r CTX_PROJECT=demo CTX_PREFIX=prs/ CTX_HOST="$OLD_HOST"
check "old server list with project: count" "$(out count)" 5

run get CTX_API_KEY=key-r CTX_KEY=roadmap CTX_HOST=http://example.com
check "plain http to another host: exit" "$code" 1
check_log "plain http: message" 'must be an https://'
run get CTX_API_KEY=key-r CTX_KEY=roadmap CTX_HOST=https://example.com/v1
check "host with a path: exit" "$code" 1

run get CTX_API_KEY=key-r CTX_KEY=roadmap CTX_HOST=http://127.0.0.1:1 CTX_RETRIES=0
check "server down: exit" "$code" 0
check "server down: ok" "$(out ok)" false
check_log "server down: warns" "^::warning::Couldn't reach"
run get CTX_API_KEY=key-r CTX_KEY=roadmap CTX_HOST=http://127.0.0.1:1 CTX_RETRIES=0 CTX_ON_ERROR=fail
check "server down+fail: exit" "$code" 1

run get CTX_API_KEY=key-r CTX_KEY=roadmap CTX_ON_ERROR=maybe
check "bad on-error: exit" "$code" 1
run get CTX_API_KEY=key-r CTX_KEY=roadmap CTX_META=yes
check "bad meta: exit" "$code" 1
run get CTX_API_KEY=key-r
check "no key input: exit" "$code" 1

# --- list -----------------------------------------------------------------------

run list CTX_API_KEY=key-r CTX_PREFIX=prs/
check "list prefix: count" "$(out count)" 5
check "list prefix: keys" "$(out keys)" '["prs/1","prs/2","prs/3","prs/4","prs/5"]'
check "list prefix: next" "$(out next)" ""

run list CTX_API_KEY=key-r CTX_PREFIX=prs/ CTX_LIMIT=2
check "list one page: count" "$(out count)" 2
check "list one page: next" "$(out next)" prs/2

run list CTX_API_KEY=key-r CTX_PREFIX=prs/ CTX_LIMIT=2 CTX_AFTER=prs/2
check "list after: keys" "$(out keys)" '["prs/3","prs/4"]'

run list CTX_API_KEY=key-r CTX_PREFIX=prs/ CTX_LIMIT=2 CTX_ALL=true
check "list all: count" "$(out count)" 5
check "list all: next" "$(out next)" ""

run list CTX_API_KEY=key-r CTX_PREFIX=prs/ CTX_LIMIT=2 CTX_ALL=true CTX_MAX_ITEMS=3
check "list max-items: count" "$(out count)" 3
check "list max-items: next" "$(out next)" prs/3
check_log "list max-items: warns" '^::warning::Stopped at max-items'

run list CTX_API_KEY=key-r CTX_PREFIX=stuck/ CTX_ALL=true
check "list empty page with next: ok" "$(out ok)" false
check_log "list empty page with next: warns" '^::warning::.*no entries but says there are more'

run list CTX_API_KEY=key-r CTX_PREFIX=prs/ CTX_TO_FILE="$work/list/prs.json"
check "list to-file: length" "$(jq length "$work/list/prs.json")" 5
check "list to-file: fields" "$(jq -c '.[0] | [.key, .etag, .size]' "$work/list/prs.json")" '["prs/1","\"2-v1\"",44]'

run list CTX_API_KEY=key-r CTX_PREFIX=nothing/
check "list empty: count" "$(out count)" 0
check "list empty: keys" "$(out keys)" '[]'
check "list empty: ok" "$(out ok)" true

run list CTX_API_KEY=key-r CTX_LIMIT=0
check "list bad limit: exit" "$code" 1
run list CTX_API_KEY=key-r CTX_LIMIT=1001
check "list limit over 1000: exit" "$code" 1

run list CTX_API_KEY=key-r CTX_PREFIX=prs/ CTX_LIMIT=08
check "list limit with a leading zero: count" "$(out count)" 5
run list CTX_API_KEY=key-r CTX_MAX_ITEMS=x
check "list bad max-items: exit" "$code" 1
check_log "list bad max-items: message" '^::error::max-items must be a whole number'

run list CTX_API_KEY=key-w
check "list write-only key: ok" "$(out ok)" false

echo "$pass passed, $fail failed"
((fail == 0))

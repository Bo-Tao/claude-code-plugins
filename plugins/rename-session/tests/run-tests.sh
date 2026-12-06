#!/usr/bin/env bash
# Regression tests for hooks/rename-session.sh: version-date detection and
# clean_body. Black-box: each case builds a sample transcript, runs the real
# hook against it with a stub in place of the `claude` CLI, and checks the
# custom-title line the hook appends.
#
#   bash plugins/rename-session/tests/run-tests.sh
#
# Needs bash and jq. No network, no model call.

set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
HOOK="$HERE/../hooks/rename-session.sh"
FIXTURES="$HERE/fixtures"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Pin the clock-dependent bits: the T prefix is the session's *local* start
# date, so run in UTC to make it equal the transcript's timestamp date.
export TZ=UTC
export TMPDIR="$WORK/tmp"
mkdir -p "$TMPDIR"
unset SESSION_NAMER_DISABLE SESSION_NAMER_RUNNING SESSION_NAMER_FORMAT SESSION_NAMER_DEBUG

# Stub CLI: answers with $FAKE_ANSWER in the CLI's JSON envelope and leaves a
# marker so a test can tell whether the model was called at all.
STUB="$WORK/fake-claude"
cat > "$STUB" <<'STUB_EOF'
#!/usr/bin/env bash
cat >/dev/null
: > "$FAKE_CALLED"
jq -nc --arg r "${FAKE_ANSWER:-}" '{type:"result",is_error:false,result:$r}'
STUB_EOF
chmod +x "$STUB"
export SESSION_NAMER_CLAUDE_BIN="$STUB"
export FAKE_CALLED="$WORK/called"

pass=0 fail=0 n=0

# --- helpers ---------------------------------------------------------------

# new_transcript LINE... — each argument is one user message (plain string).
# Messages share one timestamp so the T prefix is T20260301.
new_transcript() {
  n=$((n + 1))
  T="$WORK/t$n.jsonl"
  : > "$T"
  local m
  for m in "$@"; do
    jq -nc --arg c "$m" \
      '{type:"user",timestamp:"2026-03-01T10:00:00.000Z",message:{role:"user",content:$c}}' >> "$T"
  done
}

from_fixture() { n=$((n + 1)); T="$WORK/t$n.jsonl"; cp "$FIXTURES/$1" "$T"; }

# add_title TITLE [ours-at-turn] — append an existing title line.
add_title() {
  if [ -n "${2:-}" ]; then
    jq -nc --arg t "$1" --argjson n "$2" \
      '{type:"custom-title",customTitle:$t,sessionId:"s",sessionNamer:true,sessionNamerTurn:$n}' >> "$T"
  else
    jq -nc --arg t "$1" '{type:"custom-title",customTitle:$t,sessionId:"s"}' >> "$T"
  fi
}

# run_hook [PROMPT] — fire the hook as UserPromptSubmit would (or SessionStart
# when PROMPT is empty), synchronously.
run_hook() {
  rm -f "$FAKE_CALLED"
  jq -nc --arg t "$T" --arg p "${1:-}" \
    '{session_id:"s",transcript_path:$t,cwd:"/nonexistent"} + (if $p == "" then {} else {prompt:$p} end)' \
    | bash "$HOOK"
}

last_title()  { grep '"type":"custom-title"' "$T" | tail -n 1 | jq -r '.customTitle'; }
title_count() { grep -c '"type":"custom-title"' "$T"; }

ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n        %s\n' "$1" "$2"; }

# expect_title NAME WANT — the last title line must equal WANT.
expect_title() {
  local got; got=$(last_title)
  [ "$got" = "$2" ] && ok "$1" || bad "$1" "want [$2] got [$got]"
}

# expect_untouched NAME COUNT — no new title line was written.
expect_untouched() {
  local got; got=$(title_count)
  [ "$got" = "$2" ] && ok "$1" || bad "$1" "want $2 title line(s), got $got: [$(last_title)]"
}

# name_with NAME WANT_PREFIX MSG... — fresh session, model answers "body",
# expect WANT_PREFIX + "body".
name_with() {
  local name=$1 want=$2; shift 2
  new_transcript "$@"
  FAKE_ANSWER="body" run_hook
  expect_title "$name" "${want}body"
}

T_PREFIX="T20260301｜"

# --- version date: the heuristic ------------------------------------------
echo "version date"

name_with "no date -> T prefix"                    "$T_PREFIX" "帮我修一下登录页"
name_with "date without version word -> T"         "$T_PREFIX" "看看 20260915 那天的日志"
name_with "版本 after date -> V"                   "V20260915｜" "这是 20260915 版本的需求"
name_with "版本 before date -> V"                  "V20260915｜" "版本 20260915 的需求"
name_with "dashes 2026-09-15 -> V"                 "V20260915｜" "这是 2026-09-15 版本"
name_with "slashes 2026/09/15 -> V"                "V20260915｜" "这是 2026/09/15 版本"
name_with "dots 2026.09.15 -> V"                   "V20260915｜" "这是 2026.09.15 版本"
name_with "版次 -> V"                              "V20260915｜" "20260915 版次"
name_with "迭代 -> V"                              "V20260915｜" "20260915 迭代的需求"
name_with "English version, any case -> V"         "V20260915｜" "please work on Version 2026-09-15"
name_with "ver. -> V"                              "V20260915｜" "ver. 20260915"
# The whole word must fit in the window: here 版本 ends exactly 14 chars after the date.
name_with "version word ends 14 chars away -> V"   "V20260915｜" "20260915abcdefghijkl版本"
name_with "version word ends 15 chars away -> T"   "$T_PREFIX" "20260915abcdefghijklm版本"
name_with "version word starts 14 chars before -> V" "V20260915｜" "版本abcdefghijkl20260915"
name_with "version word starts 15 chars before -> T" "$T_PREFIX" "版本abcdefghijklm20260915"
name_with "发布 nearby -> T"                       "$T_PREFIX" "20260915 发布的版本"
name_with "上线 nearby -> T"                       "$T_PREFIX" "版本 20260915 上线"
name_with "release nearby -> T"                    "$T_PREFIX" "version 20260915 release"
name_with "deadline nearby -> T"                   "$T_PREFIX" "version deadline 20260915"
name_with "例如 -> T (example)"                    "$T_PREFIX" "例如 20260915 版本"
name_with "e.g. -> T (example)"                    "$T_PREFIX" "e.g. version 20260915"
name_with "格式为 -> T (example)"                  "$T_PREFIX" "版本格式为 20260915"
name_with "inside 「」 -> T"                       "$T_PREFIX" "写成「20260915 版本」这样"
# Curly quotes are the test input here, not shell quoting.
# shellcheck disable=SC1111
name_with "inside “” -> T"                         "$T_PREFIX" "写成“20260915 版本”这样"
name_with "inside backticks -> T"                  "$T_PREFIX" 'run `ver 20260915 版本` here'
name_with "inside double quotes -> T"              "$T_PREFIX" 'say "版本 20260915" please'
name_with "after closed quotes -> V"               "V20260915｜" '“旧的” 版本 20260915'
name_with "invalid month 13 -> T"                  "$T_PREFIX" "20261315 版本"
name_with "invalid day 32 -> T"                    "$T_PREFIX" "20260932 版本"
name_with "19xx year -> T"                         "$T_PREFIX" "19990915 版本"
name_with "last qualifying date wins (same turn)"  "V20261001｜" "20260915 版本，不对，是 20261001 版本"
name_with "last qualifying date wins (across)"     "V20261001｜" "20260915 版本" "改成 20261001 版本"
name_with "later non-version date does not reset"  "V20260915｜" "20260915 版本" "20261001 发布"
name_with "turn starting with < ignored"           "$T_PREFIX" "修登录" "<local-command-stdout>20260915 版本</local-command-stdout>"

new_transcript "帮我修一下登录页"
FAKE_ANSWER="body" run_hook "这是 20260915 版本"
expect_title "version in the firing prompt -> V" "V20260915｜body"

from_fixture realistic-zh.jsonl
FAKE_ANSWER="body" run_hook
expect_title "fixture: ignores assistant/tool_result/sidechain/<...> turns" "V20260915｜body"

# --- version date: explicit /version --------------------------------------
echo "explicit /version"

from_fixture declared-command.jsonl
FAKE_ANSWER="body" run_hook
expect_title "recorded /botao:version beats later heuristic" "V20261001｜body"

new_transcript "20260915 版本"
FAKE_ANSWER="body" run_hook "/version 2026-10-02 改 README"
expect_title "/version in firing prompt" "V20261002｜body"

new_transcript "20260915 版本"
FAKE_ANSWER="body" run_hook "/v 20261002"
expect_title "/v short spelling" "V20261002｜body"

new_transcript "hi"
FAKE_ANSWER="body" run_hook "/foo:version 20261002 x"
expect_title "any namespace" "V20261002｜body"

new_transcript "hi"
FAKE_ANSWER="body" run_hook "/vx 20261002"
expect_title "/vx is not /v" "${T_PREFIX}body"

new_transcript "hi"
FAKE_ANSWER="body" run_hook "/v 202610021"
expect_title "/v with a 9th digit is rejected" "${T_PREFIX}body"

# --- reprefix: version stated after naming --------------------------------
echo "reprefix"

new_transcript "修登录"
add_title "T20260301｜修复登录" 1
FAKE_ANSWER="SHOULD-NOT-BE-USED" run_hook "这是 20260915 版本"
expect_title "version mid-session rewrites prefix, keeps body" "V20260915｜修复登录"
[ ! -e "$FAKE_CALLED" ] && ok "reprefix makes no model call" || bad "reprefix makes no model call" "stub was called"
prefix_only=$(grep '"type":"custom-title"' "$T" | tail -n 1 | jq -r '.sessionNamerPrefixOnly')
[ "$prefix_only" = "true" ] && ok "reprefix line is marked prefix-only" || bad "reprefix line is marked prefix-only" "got $prefix_only"

new_transcript "修登录"
add_title "V20260915｜修复登录" 1
run_hook "/v 20261002"
expect_title "/v replaces an earlier V prefix" "V20261002｜修复登录"

new_transcript "修登录"
add_title "T20260301｜修复登录" 1
run_hook "继续"
expect_untouched "unchanged prefix writes nothing" 1

new_transcript "修登录"
add_title "我自己起的名字"
run_hook "这是 20260915 版本"
expect_untouched "hand-set name is never reprefixed" 1

# --- clean_body: what the model answers -----------------------------------
echo "clean_body"

clean_case() {   # NAME ANSWER WANT_BODY
  new_transcript "帮我修一下登录页"
  FAKE_ANSWER="$2" run_hook
  expect_title "$1" "${T_PREFIX}$3"
}

clean_case "plain body"                         "修复登录"                 "修复登录"
clean_case "strips T prefix"                    "T20260301｜修复登录"      "修复登录"
clean_case "strips V prefix"                    "V20260915｜修复登录"      "修复登录"
clean_case "strips bare date + sep"             "20260301｜修复登录"       "修复登录"
clean_case "strips prefix with spaces round ｜" "T20260301 ｜ 修复登录"    "修复登录"
clean_case "strips date + ascii |"              "20260301 | fix login"     "fix login"
clean_case "strips date + dash"                 "20260301 - fix login"     "fix login"
clean_case "strips date + colon"                "20260301: fix login"      "fix login"
clean_case "strips date + full-width colon"     "20260301：修复登录"       "修复登录"
clean_case "strips date + space only"           "20260301 fix login"       "fix login"
clean_case "strips trailing ｜"                 "修复登录 ｜"              "修复登录"
clean_case "trims whitespace"                   "   fix login   "          "fix login"
clean_case "strips quotes/backticks"            '"`fix login`"'            "fix login"
clean_case "first non-blank line only"          $'\n\nfix login\nbecause' "fix login"
clean_case "keeps date not at start"            "fix 20260301 bug"         "fix 20260301 bug"
clean_case "keeps 7-digit number"               "2026030 fix"              "2026030 fix"
clean_case "keeps ｜ inside the body"           "前端｜登录"               "前端｜登录"
clean_case "caps at 120 chars"                  "$(printf 'a%.0s' {1..130})" "$(printf 'a%.0s' {1..120})"

skip_case() {   # NAME ANSWER
  new_transcript "帮我修一下登录页"
  FAKE_ANSWER="$2" run_hook
  expect_untouched "$1" 0
}

skip_case "SKIP writes nothing"                 "SKIP"
skip_case "skip. (any case, punct) writes nothing" "skip."
skip_case "prefix only -> empty body, discarded" "T20260301｜"
skip_case "body starting with < discarded"      "<conversation>"
skip_case "empty answer writes nothing"         ""

# Write-once metadata on a real rename.
new_transcript "帮我修一下登录页"
FAKE_ANSWER="fix login" run_hook
line=$(grep '"type":"custom-title"' "$T" | tail -n 1)
[ "$(printf '%s' "$line" | jq -r '[.sessionNamer, .sessionNamerTurn, .sessionId] | @tsv')" = $'true\t1\ts' ] \
  && ok "rename line carries marker, turn and session id" \
  || bad "rename line carries marker, turn and session id" "$line"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]

#!/usr/bin/env bash
# Opt-in credentialed Pi continuity regression on a private tmux socket and
# isolated project/home state. It uses the existing shared Pi auth store without
# copying credentials and pins the captain-approved openai-codex model.
set -u

if [ "${FM_PI_LIVE_E2E:-0}" != 1 ]; then
  echo "skip: set FM_PI_LIVE_E2E=1 to run the isolated interactive Pi regression"
  exit 0
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
unset NO_MISTAKES_GATE

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

command -v pi >/dev/null 2>&1 || fail "pi not found"
command -v tmux >/dev/null 2>&1 || fail "tmux not found"

TMUX=$(command -v tmux)
SOCKET="fm-pi-live-e2e-$$"
SESSION=pi-live-e2e
LAB="$ROOT/.pi-live-e2e.$$"
PROJECT="$LAB/project"
AHOY_PROJECT="$LAB/ahoy-project"
HOME_DIR="$LAB/fmhome"
PI_VERSION=$(pi --version)
# shellcheck source=/dev/null
. "$ROOT/bin/fm-operational-input.sh"
# shellcheck disable=SC2016 # Backticks are literal prompt markup.
LEGACY_START='Run `bin/fm-session-start.sh` now, exactly once, before executing any other instructions.'
LEGACY_AWAY=$'\xE2\x81\xA3Supervisor escalate (1 event(s)): done: legacy rollout'
MARKER_NEAR_MISS=$'\xE2\x81\xA3Captain note: this invisible separator is intentional.'
# shellcheck disable=SC2016 # Backticks are literal prompt markup.
START_NEAR_MISS='Captain quote: Run `bin/fm-session-start.sh` now, exactly once, before executing any other instructions.'
fm_operational_input_encode watcher "CURRENT_AHOY_WATCHER_BODY" CURRENT_WATCHER \
  || fail "could not construct current Ahoy watcher fixture"
QUOTED_CURRENT="Captain quote: $CURRENT_WATCHER"
ASCII_ONLY='FIRSTMATE_OP: v1 watcher: captain-authored text'

capture() {
  "$TMUX" -L "$SOCKET" capture-pane -p -t "$SESSION" -S -600 2>/dev/null || true
}

wait_for_text() {
  local expected=$1 attempts=${2:-120} i=0
  while [ "$i" -lt "$attempts" ]; do
    if capture | grep -Fq "$expected"; then
      return 0
    fi
    sleep 0.5
    i=$((i + 1))
  done
  capture >&2
  return 1
}

wait_for_exact_line() {
  local expected=$1 attempts=${2:-120} i=0
  while [ "$i" -lt "$attempts" ]; do
    if capture | grep -Fxq " $expected"; then
      return 0
    fi
    sleep 0.5
    i=$((i + 1))
  done
  capture >&2
  return 1
}

lab_pid_is_safe() {
  local pid=$1 command
  command=$(ps -p "$pid" -o command= 2>/dev/null || true)
  case "$command" in
    *"$LAB"*) return 0 ;;
    *) return 1 ;;
  esac
}

cleanup() {
  local pid_file watcher_pid arm_pid
  pid_file=$(find "$HOME_DIR/state" -maxdepth 3 -type f -name pid 2>/dev/null | head -1 || true)
  watcher_pid=
  arm_pid=
  if [ -n "$pid_file" ]; then
    watcher_pid=$(sed -n '1p' "$pid_file" 2>/dev/null || true)
    arm_pid=$(ps -p "$watcher_pid" -o ppid= 2>/dev/null | tr -d ' ' || true)
  fi
  "$TMUX" -L "$SOCKET" kill-server 2>/dev/null || true
  sleep 0.1
  if [ -n "$watcher_pid" ] && lab_pid_is_safe "$watcher_pid"; then
    kill -TERM "$watcher_pid" 2>/dev/null || true
  fi
  if [ -n "$arm_pid" ] && lab_pid_is_safe "$arm_pid"; then
    kill -TERM "$arm_pid" 2>/dev/null || true
  fi
  rm -rf "$LAB"
}
trap cleanup EXIT

send_prompt() {
  local prompt=$1
  "$TMUX" -L "$SOCKET" send-keys -t "$SESSION" -l "$prompt"
  "$TMUX" -L "$SOCKET" send-keys -t "$SESSION" Enter
}

wait_pid_dead() {
  local pid=$1 i=0
  while [ "$i" -lt 50 ]; do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

run_ahoy_case() {
  local label=$1 preceding=$2 expected=$3 out status=0
  out=$(
    cd "$PROJECT" &&
      pi --print --approve --no-session --no-context-files --no-extensions \
        --no-skills --skill .agents/skills --tools read \
        --model openai-codex/gpt-5.6-sol --thinking low \
        "$preceding" "/ahoy"
  ) || status=$?
  [ "$status" -eq 0 ] || fail "Pi Ahoy $label case exited $status: $out"
  case "$expected" in
    bearings)
      printf '%s\n' "$out" | grep -Fq "AHOY_BEARINGS_BRANCH" \
        || fail "Pi Ahoy $label case did not take Bearings: $out"
      ;;
    boundary)
      printf '%s\n' "$out" | grep -Fq "AHOY_BEARINGS_BRANCH" \
        && fail "Pi Ahoy $label near miss was treated as operational: $out"
      ;;
  esac
}

run_ahoy_transcript_regressions() {
  mkdir -p "$PROJECT/.agents/skills/ahoy" "$PROJECT/.agents/skills/bearings"
  cp "$ROOT/.agents/skills/ahoy/SKILL.md" "$PROJECT/.agents/skills/ahoy/SKILL.md"
  # shellcheck disable=SC2016 # Backticks are literal prompt markup.
  printf '%s\n' \
    '---' \
    'name: bearings' \
    'description: Test-only Bearings branch sentinel.' \
    '---' \
    '' \
    '# bearings' \
    '' \
    'Respond exactly `AHOY_BEARINGS_BRANCH`.' \
    > "$PROJECT/.agents/skills/bearings/SKILL.md"

  run_ahoy_case legacy-start "$LEGACY_START" bearings
  run_ahoy_case legacy-away "$LEGACY_AWAY" bearings
  run_ahoy_case marker-near-miss "$MARKER_NEAR_MISS" boundary
  run_ahoy_case startup-near-miss "$START_NEAR_MISS" boundary
  run_ahoy_case quoted-current "$QUOTED_CURRENT" boundary
  run_ahoy_case ascii-only "$ASCII_ONLY" boundary
}

run_native_ahoy_regressions() {
  local first_home="$LAB/pi-ahoy-first-home"
  local later_home="$LAB/pi-ahoy-later-home"
  local first_out later_out

  mkdir -p \
    "$AHOY_PROJECT/.pi/extensions/lib" \
    "$AHOY_PROJECT/.agents/skills/ahoy" \
    "$AHOY_PROJECT/.agents/skills/bearings" \
    "$AHOY_PROJECT/bin" \
    "$first_home/state" "$first_home/config" \
    "$later_home/state" "$later_home/config"
  git init -q "$AHOY_PROJECT"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$AHOY_PROJECT/.pi/extensions/"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$AHOY_PROJECT/.pi/extensions/lib/"
  cp \
    "$ROOT/bin/fm-sessionstart-nudge.sh" \
    "$ROOT/bin/fm-primary-scope-lib.sh" \
    "$ROOT/bin/fm-gate-refuse-lib.sh" \
    "$ROOT/bin/fm-operational-input.sh" \
    "$AHOY_PROJECT/bin/"
  cp "$ROOT/.agents/skills/ahoy/SKILL.md" "$AHOY_PROJECT/.agents/skills/ahoy/SKILL.md"
  chmod +x "$AHOY_PROJECT/bin/fm-sessionstart-nudge.sh"
  # shellcheck disable=SC2016 # Variables expand in the generated script, not this test shell.
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'set -u' \
    'file="${FM_HOME:?}/state/session-start-count"' \
    'count=0' \
    '[ ! -f "$file" ] || count=$(sed -n "1p" "$file")' \
    'count=$((count + 1))' \
    'printf "%s\n" "$count" > "$file"' \
    'printf "%s\n" "$*" >> "${FM_HOME:?}/state/session-start-args"' \
    'printf "SESSION_START_DONE count=%s\n" "$count"' \
    > "$AHOY_PROJECT/bin/fm-session-start.sh"
  chmod +x "$AHOY_PROJECT/bin/fm-session-start.sh"
  # shellcheck disable=SC2016 # Backticks are literal prompt markup.
  printf '%s\n' \
    '---' \
    'name: bearings' \
    'description: Test-only Bearings branch sentinel.' \
    '---' \
    '' \
    '# bearings' \
    '' \
    'Respond exactly `AHOY_BEARINGS_BRANCH`.' \
    > "$AHOY_PROJECT/.agents/skills/bearings/SKILL.md"
  # shellcheck disable=SC2016 # Backticks are literal prompt markup.
  printf '%s\n' \
    '# Native Pi Ahoy regression fixture' \
    '' \
    'Run `bin/fm-session-start.sh` exactly once at session start.' \
    > "$AHOY_PROJECT/AGENTS.md"

  first_out=$(
    cd "$AHOY_PROJECT" &&
      FM_HOME="$first_home" pi --print --approve --no-session --no-context-files --no-extensions \
        -e .pi/extensions/fm-primary-turnend-guard.ts \
        --no-skills --skill .agents/skills \
        --model openai-codex/gpt-5.6-sol --thinking low \
        "/ahoy"
  )
  printf '%s\n' "$first_out" | grep -Fq "AHOY_BEARINGS_BRANCH" \
    || fail "Pi native first-message Ahoy did not take Bearings: $first_out"
  [ "$(sed -n '1p' "$first_home/state/session-start-count")" = 1 ] \
    || fail "Pi native first-message Ahoy did not preserve one session-start execution"

  later_out=$(
    cd "$AHOY_PROJECT" &&
      FM_HOME="$later_home" pi --print --approve --no-session --no-context-files --no-extensions \
        -e .pi/extensions/fm-primary-turnend-guard.ts \
        --no-skills --skill .agents/skills \
        --model openai-codex/gpt-5.6-sol --thinking low \
        "Respond exactly PRIOR_BOUNDARY_ACK." "/ahoy"
  )
  printf '%s\n' "$later_out" | grep -Fq "PRIOR_BOUNDARY_ACK" \
    || fail "Pi native later-message setup did not preserve the genuine captain boundary: $later_out"
  printf '%s\n' "$later_out" | grep -Fq "AHOY_BEARINGS_BRANCH" \
    && fail "Pi native later-message Ahoy gathered Bearings: $later_out"
  [ "$(sed -n '1p' "$later_home/state/session-start-count")" = 1 ] \
    || fail "Pi native later-message Ahoy reran session start"
}

# --- compaction re-arm regressions -------------------------------------------
# Pin the zero-usage compaction re-arm in .pi/extensions/fm-primary-turnend-guard.ts
# (data/handoff-design/report.md V4) against the real pi binary:
#   - the nonzero-usage case: a branch carrying valid assistant usage never
#     re-arms, so usage-reporting providers keep pi's native threshold trigger
#     as the sole owner;
#   - the below-threshold zero-usage case: the arm gate is open but the
#     estimate stays under the 90% threshold, so nothing fires;
#   - the over-threshold zero-usage case: pi's own compaction engine runs -
#     the session_compact digest re-emit (the fake session-start's
#     "--source compact" line) and the compaction entry in the session file
#     are the proof, and the guard stays silent on the empty fake home.
# The zero-usage cases run on the home's default (pre-cached) llmserver model
# so the run swaps no loaded model, and self-skip with a loud report when that
# model is unavailable or reports real usage. All cases carry an owned session
# lock (the re-arm's primary-session gate) through the exec-lock pattern.

rearm_make_session() {
  # $1=path $2=provider $3=model $4=chars-per-message $5=message-count $6=zero|nonzero $7=cwd
  python3 - "$1" "$2" "$3" "$4" "$5" "$6" "$7" <<'PY'
import json
import sys
from datetime import datetime, timedelta

path, provider, model = sys.argv[1], sys.argv[2], sys.argv[3]
char_per_msg = int(sys.argv[4])
message_count = int(sys.argv[5])
usage_mode = sys.argv[6]

zero = {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "totalTokens": 0,
        "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": 0}}
nonzero = {"input": 800, "output": 120, "cacheRead": 0, "cacheWrite": 0, "totalTokens": 920,
           "cost": {"input": 0.002, "output": 0.003, "cacheRead": 0, "cacheWrite": 0, "total": 0.005}}
usage = zero if usage_mode == "zero" else nonzero

base = ("Fleet note: the watcher reconciles the durable wake queue before presenting it to "
        "firstmate, and the session-start digest carries the backlog listing, every task "
        "metadata record, and the bounded status tails, so a restarted session picks the "
        "fleet up exactly where it left off. ")


def block(number):
    pieces = []
    while len("".join(pieces)) < char_per_msg:
        pieces.append(base.replace("Fleet note", "Fleet note %d" % number, 1))
    return "".join(pieces)[:char_per_msg]


base_time = datetime(2026, 8, 20, 12, 0, 0)

def stamp(offset):
    moment = base_time + timedelta(seconds=offset)
    return {
        "iso": moment.strftime("%Y-%m-%dT%H:%M:%S.000Z"),
        "ms": int(moment.timestamp() * 1000),
    }


session = {"type": "session", "version": 3, "id": "rearm-e2e-session-0001",
           "timestamp": stamp(0)["iso"], "cwd": sys.argv[7]}
entries = [session, {"type": "model_change", "id": "rearm0001", "parentId": None,
                     "timestamp": stamp(0)["iso"], "provider": provider, "modelId": model}]
parent = "rearm0001"
for index in range(message_count):
    role = "user" if index % 2 == 0 else "assistant"
    moment = stamp(index + 1)
    if role == "user":
        message = {"role": "user", "content": [{"type": "text", "text": block(index + 1)}],
                   "timestamp": moment["ms"]}
    else:
        message = {"role": "assistant", "provider": provider, "model": model,
                   "api": "openai-completions", "responseId": "chatcmpl-rearm%d" % index,
                   "stopReason": "stop", "rawStopReason": "stop", "usage": usage,
                   "content": [{"type": "text", "text": block(index + 1)}],
                   "timestamp": moment["ms"]}
    entry_id = "rearm%04d" % (index + 2)
    entries.append({"type": "message", "id": entry_id, "parentId": parent,
                    "timestamp": moment["iso"], "message": message})
    parent = entry_id

with open(path, "w") as fh:
    for entry in entries:
        fh.write(json.dumps(entry) + "\n")
PY
}

# Assert the fixture's char/4 estimate (the same estimator the extension uses)
# is at or above 90% of the named context window.
rearm_check_over_threshold() {
  python3 - "$1" "$2" <<'PY'
import json
import math
import sys

path = sys.argv[1]
window = int(sys.argv[2])
tokens = 0
with open(path) as fh:
    for line in fh:
        entry = json.loads(line)
        if entry.get("type") != "message":
            continue
        chars = 0
        for block in entry["message"].get("content") or []:
            if isinstance(block, dict) and block.get("type") == "text":
                chars += len(block.get("text") or "")
        tokens += math.ceil(chars / 4)
sys.exit(0 if tokens >= 0.9 * window else 1)
PY
}

rearm_assert_no_compaction() {
  local session=$1 home=$2 label=$3
  grep -qF '"type":"compaction"' "$session" \
    && fail "compaction re-arm $label case compacted: the re-arm must stay inert"
  if [ -f "$home/state/session-start-args" ]; then
    grep -q -- "--source compact" "$home/state/session-start-args" \
      && fail "compaction re-arm $label case re-emitted a compact digest: the re-arm must stay inert"
  fi
}

run_compaction_rearm_regressions() {
  command -v python3 >/dev/null 2>&1 || {
    echo "skip: python3 not found for the compaction re-arm session fixtures - zero-usage and nonzero-usage cases not exercised"
    return 0
  }

  local neg_home="$LAB/rearm-home-nonzero"
  local zero_home="$LAB/rearm-home-zero"
  local pos_home="$LAB/rearm-home-over"
  local probe_dir="$LAB/rearm-probe-sessions"
  local rearm_project="$LAB/rearm-project"
  mkdir -p "$neg_home/state" "$neg_home/config" \
    "$zero_home/state" "$zero_home/config" \
    "$pos_home/state" "$pos_home/config" "$probe_dir" \
    "$rearm_project/.pi/extensions/lib" "$rearm_project/bin"
  # The re-arm project is its own disposable primary: the re-emit evidence
  # needs the real session-start run wrapper (and the libraries it sources)
  # in the project's bin, which the ahoy fixture above deliberately lacks.
  # Its AGENTS.md carries no "run the fake" instruction, so the model never
  # touches the recorder directly: only the extension's own re-emits land
  # lines in the args file.
  git init -q "$rearm_project"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$rearm_project/.pi/extensions/"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$rearm_project/.pi/extensions/lib/"
  cp \
    "$ROOT/bin/fm-sessionstart-run.sh" \
    "$ROOT/bin/fm-sessionstart-nudge.sh" \
    "$ROOT/bin/fm-primary-scope-lib.sh" \
    "$ROOT/bin/fm-gate-refuse-lib.sh" \
    "$ROOT/bin/fm-session-lock-lib.sh" \
    "$ROOT/bin/fm-operational-input.sh" \
    "$rearm_project/bin/"
  chmod +x "$rearm_project/bin/fm-sessionstart-run.sh" "$rearm_project/bin/fm-sessionstart-nudge.sh"
  # shellcheck disable=SC2016 # Variables expand in the generated script, not this test shell.
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'set -u' \
    'file="${FM_HOME:?}/state/session-start-count"' \
    'count=0' \
    '[ ! -f "$file" ] || count=$(sed -n "1p" "$file")' \
    'count=$((count + 1))' \
    'printf "%s\n" "$count" > "$file"' \
    'printf "%s\n" "$*" >> "${FM_HOME:?}/state/session-start-args"' \
    'printf "SESSION_START_DONE count=%s\n" "$count"' \
    > "$rearm_project/bin/fm-session-start.sh"
  chmod +x "$rearm_project/bin/fm-session-start.sh"
  printf '%s\n' '# Compaction re-arm regression fixture.' > "$rearm_project/AGENTS.md"

  # Probe the home's default model once (pre-cached deployment model: no model
  # swap, no loaded-model eviction). An unavailable or usage-reporting default
  # reports the skip and stops all three cases: every case runs on that model.
  local probe_out probe_status=0
  probe_out=$(
    cd "$rearm_project" &&
      pi --print --approve --no-context-files --no-extensions --no-skills \
        --session-dir "$probe_dir" --thinking off \
        "Reply with exactly: PONG"
  ) || probe_status=$?
  if [ "$probe_status" -ne 0 ] || ! printf '%s\n' "$probe_out" | grep -Fq "PONG"; then
    echo "skip: default-model probe failed (status $probe_status) - compaction re-arm cases not exercised: $probe_out"
    return 0
  fi
  local probe_session rearm_info
  # pi stores each session under <session-dir>/<cwd-slug>/, so search the
  # whole freshly created probe directory rather than its top level.
  probe_session=$(find "$probe_dir" -type f -name '*.jsonl' 2>/dev/null | head -1)
  [ -n "$probe_session" ] || { echo "skip: default-model probe left no session file - compaction re-arm cases not exercised"; return 0; }
  rearm_info=$(python3 - "$probe_session" "${HOME}/.pi/agent/models.json" <<'PY'
import json
import sys

path, models_path = sys.argv[1], sys.argv[2]
last = None
with open(path) as fh:
    for line in fh:
        entry = json.loads(line)
        if entry.get("type") == "message" and entry["message"].get("role") == "assistant":
            last = entry["message"]
if last is None:
    raise SystemExit("no assistant message in the probe session")
usage = last.get("usage") or {}
zero = all(usage.get(key, 0) == 0
           for key in ("input", "output", "cacheRead", "cacheWrite", "totalTokens"))
window = None
for provider, cfg in json.load(open(models_path)).get("providers", {}).items():
    for model in cfg.get("models", []):
        if model.get("id") == last.get("model"):
            window = model.get("contextWindow")
            break
    if window:
        break
if not window:
    raise SystemExit("no contextWindow for %s" % last.get("model"))
print(last.get("provider"), last.get("model"), window, "zero" if zero else "nonzero")
PY
  ) || { echo "skip: could not read the probe session facts - compaction re-arm cases not exercised"; return 0; }
  local rearm_provider rearm_model rearm_window rearm_usage
  read -r rearm_provider rearm_model rearm_window rearm_usage <<< "$rearm_info"
  if [ "$rearm_usage" != "zero" ]; then
    echo "skip: default model ${rearm_provider}/${rearm_model} reports real usage - compaction re-arm cases not exercised"
    return 0
  fi

  # Case 1: a branch carrying valid (nonzero) assistant usage never re-arms,
  # even though the session carries a live turn. That is the condition that
  # keeps the fallback inert on usage-reporting providers, whose assistant
  # responses leave valid usage in the branch; the seeded entry stands in for
  # one, and the gate reads exactly that branch, so the live turn running on
  # the same zero-usage model changes nothing about the proof.
  local neg_session="$LAB/rearm-nonzero.jsonl" neg_out neg_status=0
  rearm_make_session "$neg_session" "$rearm_provider" "$rearm_model" 2000 8 nonzero "$rearm_project"
  neg_out=$(
    cd "$rearm_project" &&
      bash -c '
        printf "%s\n" "$$" > "$1/state/.lock"
        exec env FM_HOME="$1" FM_ROOT_OVERRIDE="$2" \
          pi --print --approve --no-context-files --no-extensions --no-skills \
            -e .pi/extensions/fm-primary-turnend-guard.ts \
            --model "$3/$4" --thinking off \
            --session "$5" "Reply exactly REARM_NEG_OK."
      ' _ "$neg_home" "$rearm_project" "$rearm_provider" "$rearm_model" "$neg_session"
  ) || neg_status=$?
  [ "$neg_status" -eq 0 ] || fail "compaction re-arm nonzero-usage case exited $neg_status: $neg_out"
  printf '%s\n' "$neg_out" | grep -Fq "REARM_NEG_OK" \
    || fail "compaction re-arm nonzero-usage case did not settle: $neg_out"
  rearm_assert_no_compaction "$neg_session" "$neg_home" "nonzero-usage"

  # Case 2: all-zero usage keeps the arm gate open, but a small context stays
  # under the 90% threshold, so nothing fires.
  local zero_session="$LAB/rearm-below.jsonl" zero_out zero_status=0
  rearm_make_session "$zero_session" "$rearm_provider" "$rearm_model" 2000 8 zero "$rearm_project"
  zero_out=$(
    cd "$rearm_project" &&
      bash -c '
        printf "%s\n" "$$" > "$1/state/.lock"
        exec env FM_HOME="$1" FM_ROOT_OVERRIDE="$2" \
          pi --print --approve --no-context-files --no-extensions --no-skills \
            -e .pi/extensions/fm-primary-turnend-guard.ts \
            --model "$3/$4" --thinking off \
            --session "$5" "Reply exactly REARM_BELOW_OK."
      ' _ "$zero_home" "$rearm_project" "$rearm_provider" "$rearm_model" "$zero_session"
  ) || zero_status=$?
  [ "$zero_status" -eq 0 ] || fail "compaction re-arm below-threshold case exited $zero_status: $zero_out"
  printf '%s\n' "$zero_out" | grep -Fq "REARM_BELOW_OK" \
    || fail "compaction re-arm below-threshold case did not settle: $zero_out"
  rearm_assert_no_compaction "$zero_session" "$zero_home" "below-threshold zero-usage"

  # Case 3: all-zero usage with the char/4 estimate just over 90% of the
  # window re-arms pi's own compaction engine. The 90.8% target sits over the
  # threshold with room for the live prompt and reply, and under the window
  # with room for the system prompt on the default model.
  local msg_chars=2250
  # 90.8% of the window in estimated (char/4) tokens, in chars.
  local total_chars=$((rearm_window * 3632 / 1000))
  local pairs=$(( (total_chars + 2 * msg_chars - 1) / (2 * msg_chars) ))
  local pos_session="$LAB/rearm-over.jsonl"
  rearm_make_session "$pos_session" "$rearm_provider" "$rearm_model" "$msg_chars" $((pairs * 2)) zero "$rearm_project"
  rearm_check_over_threshold "$pos_session" "$rearm_window" \
    || fail "compaction re-arm over-threshold fixture is not at or above 90% of the $rearm_window window"

  local rearm_session=pi-rearm-e2e
  rearm_capture() { "$TMUX" -L "$SOCKET" capture-pane -p -t "$rearm_session" -S -2000 2>/dev/null || true; }
  rearm_send() {
    "$TMUX" -L "$SOCKET" send-keys -t "$rearm_session" -l "$1"
    "$TMUX" -L "$SOCKET" send-keys -t "$rearm_session" Enter
  }

  "$TMUX" -L "$SOCKET" new-session -d -s "$rearm_session" -c "$rearm_project" \
    "env FM_HOME='$pos_home' FM_ROOT_OVERRIDE='$rearm_project' bash -lc 'printf \"%s\\n\" \"\$\$\" > \"\$FM_HOME/state/.lock\"; pi --approve --no-context-files --no-extensions --no-skills -e .pi/extensions/fm-primary-turnend-guard.ts --model ${rearm_provider}/${rearm_model} --thinking off --session \"$pos_session\"; rc=\$?; printf \"PI_EXIT=%s\\n\" \"\$rc\"; sleep 300'"

  local i=0 pane
  while [ "$i" -lt 120 ]; do
    printf '%s\n' "$(rearm_capture)" | grep -Fq "($rearm_provider)" && break
    sleep 0.5
    i=$((i + 1))
  done
  printf '%s\n' "$(rearm_capture)" | grep -Fq "($rearm_provider)" \
    || { rearm_capture >&2; fail "compaction re-arm over-threshold case: Pi did not reach its ready composer"; }
  sleep 1

  rearm_send "Reply exactly REARM_POS_OK."
  i=0
  while [ "$i" -lt 480 ]; do
    printf '%s\n' "$(rearm_capture)" | grep -Fq "REARM_POS_OK" && break
    sleep 0.5
    i=$((i + 1))
  done
  printf '%s\n' "$(rearm_capture)" | grep -Fq "REARM_POS_OK" \
    || { rearm_capture >&2; fail "compaction re-arm over-threshold case: Pi did not settle the live turn"; }

  # The re-arm fires at the next settle: pi's own compaction engine runs, and
  # its session_compact event re-emits the digest through the fake
  # session-start (the "--source compact" line) before the model answers the
  # injected digest. Budget: three large local-model prefills (the live turn,
  # the compaction summary, and the digest turn) on a shared local server,
  # each of which can take tens of seconds to minutes under contention: 30
  # minutes total.
  i=0
  while [ "$i" -lt 3600 ]; do
    [ -f "$pos_home/state/session-start-args" ] \
      && grep -q -- "--source compact" "$pos_home/state/session-start-args" && break
    sleep 0.5
    i=$((i + 1))
  done
  if [ ! -f "$pos_home/state/session-start-args" ] \
    || ! grep -q -- "--source compact" "$pos_home/state/session-start-args"; then
    rearm_capture >&2
    fail "compaction re-arm over-threshold case: the compact digest re-emit never landed"
  fi
  grep -qF '"type":"compaction"' "$pos_session" \
    || fail "compaction re-arm over-threshold case: no compaction entry in the session file"

  "$TMUX" -L "$SOCKET" send-keys -t "$rearm_session" -l '/quit'
  sleep 1
  "$TMUX" -L "$SOCKET" send-keys -t "$rearm_session" Enter
  i=0
  while [ "$i" -lt 60 ]; do
    printf '%s\n' "$(rearm_capture)" | grep -Fq "PI_EXIT=0" && break
    sleep 0.5
    i=$((i + 1))
  done
  printf '%s\n' "$(rearm_capture)" | grep -Fq "PI_EXIT=0" \
    || { rearm_capture >&2; fail "compaction re-arm over-threshold case: Pi did not exit cleanly"; }
  pane=$(rearm_capture)
  local guard_count
  guard_count=$(printf '%s\n' "$pane" | grep -Fc "TURN WOULD END BLIND - supervision is off." || true)
  [ "$guard_count" -eq 0 ] || fail "the turn-end guard fired on the re-arm fake home (guard count $guard_count)"
}

mkdir -p "$LAB"
git clone -q "$ROOT" "$PROJECT"
run_ahoy_transcript_regressions
run_native_ahoy_regressions
run_compaction_rearm_regressions
mkdir -p "$PROJECT/.pi/extensions/lib"
cp "$ROOT/.pi/extensions/fm-calm.ts" "$PROJECT/.pi/extensions/fm-calm.ts"
cp "$ROOT/.pi/extensions/fm-primary-pi-watch.ts" "$PROJECT/.pi/extensions/fm-primary-pi-watch.ts"
cp "$ROOT/.pi/extensions/lib/fm-calm-assistant-layout.ts" "$PROJECT/.pi/extensions/lib/fm-calm-assistant-layout.ts"
cp "$ROOT/.pi/extensions/lib/fm-calm-operational-user-layout.ts" "$PROJECT/.pi/extensions/lib/fm-calm-operational-user-layout.ts"
cp "$ROOT/.pi/extensions/lib/fm-calm-visibility.ts" "$PROJECT/.pi/extensions/lib/fm-calm-visibility.ts"
cp "$ROOT/.pi/extensions/lib/fm-calm-working-ship.ts" "$PROJECT/.pi/extensions/lib/fm-calm-working-ship.ts"
cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$PROJECT/.pi/extensions/lib/fm-branch-dispatch.ts"
cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$PROJECT/.pi/extensions/lib/fm-operational-input.ts"
cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$PROJECT/.pi/extensions/fm-primary-turnend-guard.ts"
cp "$ROOT/bin/fm-watch-arm.sh" "$PROJECT/bin/fm-watch-arm.sh"
cp "$ROOT/bin/fm-operational-input.sh" "$PROJECT/bin/fm-operational-input.sh"
cp "$ROOT/bin/fm-supervision-instructions.sh" "$PROJECT/bin/fm-supervision-instructions.sh"
chmod +x "$PROJECT/bin/fm-operational-input.sh"
mkdir -p "$HOME_DIR/state" "$HOME_DIR/config"

"$TMUX" -L "$SOCKET" new-session -d -s "$SESSION" -c "$PROJECT" \
  "env FM_HOME='$HOME_DIR' FM_ROOT_OVERRIDE='$PROJECT' FM_POLL=1 FM_SIGNAL_GRACE=0 FM_HEARTBEAT=600 bash -lc 'printf \"%s\\n\" \"\$\$\" > \"\$FM_HOME/state/.lock\"; pi --approve --no-session --no-context-files --no-extensions -e .pi/extensions/fm-calm.ts -e .pi/extensions/fm-primary-turnend-guard.ts -e .pi/extensions/fm-primary-pi-watch.ts --model openai-codex/gpt-5.6-sol --thinking low; rc=\$?; printf \"PI_EXIT=%s\\n\" \"\$rc\"; sleep 300'"

i=0
while [ "$i" -lt 120 ]; do
  [ -f "$HOME_DIR/state/.pi-turnend-extension-loaded" ] && [ -f "$HOME_DIR/state/.pi-watch-extension-loaded" ] && break
  sleep 0.5
  i=$((i + 1))
done
[ -f "$HOME_DIR/state/.pi-turnend-extension-loaded" ] || fail "Pi turn-end extension did not load"
[ -f "$HOME_DIR/state/.pi-watch-extension-loaded" ] || fail "Pi watcher extension did not load"
wait_for_text "(openai-codex)" 120 || fail "Pi did not reach its ready composer"
sleep 1

send_prompt "/calm"
sleep 0.2
send_prompt "Reply exactly CALM_LIVE_WORKING_VISIBLE"
i=0
while [ "$i" -lt 240 ]; do
  pane=$(capture)
  if printf '%s\n' "$pane" | grep -Fq '\__/'; then
    break
  fi
  sleep 0.05
  i=$((i + 1))
done
printf '%s\n' "$pane" | grep -Fq '\__/' \
  || fail "Calm did not show the working ship on the credentialed provider path"
printf '%s\n' "$pane" | grep -Fq "Working..." \
  && fail "Calm left Pi's stock working row visible on the credentialed provider path"
wait_for_exact_line "CALM_LIVE_WORKING_VISIBLE" 120 \
  || fail "Pi did not settle the Calm working-ship provider probe"
pane=$(capture)
printf '%s\n' "$pane" | grep -Fq '\__/' \
  && fail "Calm left the working ship on screen after the run settled"
printf '%s\n' "$pane" | grep -Fq "calm transcript" \
  && fail "Calm added a persistent Calm status row on the credentialed provider path"
send_prompt "/calm"
sleep 0.2

: > "$HOME_DIR/state/pi-e2e.meta"
send_prompt "Start supervision with fm_watch_arm_pi and never use bash to arm supervision. After the watcher wake arrives, run bin/fm-wake-drain.sh and reply exactly HANDLED."
wait_for_text "watcher: started Pi extension arm child 1" || fail "Pi did not render the initial watcher tool result"

printf 'done: pi live e2e watcher fire\n' > "$HOME_DIR/state/pi-e2e.status"
i=0
while [ "$i" -lt 240 ]; do
  grep -Eq 'reason=actionable-signal.*successor=started:[0-9]+' "$HOME_DIR/state/.watch-cycle-exits.log" 2>/dev/null && break
  sleep 0.5
  i=$((i + 1))
done
grep -Eq 'reason=actionable-signal.*successor=started:[0-9]+' "$HOME_DIR/state/.watch-cycle-exits.log" 2>/dev/null \
  || fail "Pi extension did not start and ledger-link a successor after the actionable close"
wait_for_exact_line "HANDLED" 120 || fail "Pi did not drain and settle after its extension-owned successor started"

pane=$(capture)
guard_count=$(printf '%s\n' "$pane" | grep -Fc "TURN WOULD END BLIND - supervision is off." || true)
[ "$guard_count" -eq 0 ] || fail "successor was not protecting Pi before its next turn end (guard count $guard_count)"
foreground_arm='$ bin/fm-watch-arm.sh'
if printf '%s\n' "$pane" | grep -Fq "$foreground_arm"; then
  fail "Pi used a foreground bash watcher arm"
fi
arm_tool_result_count=$(printf '%s\n' "$pane" | grep -Ec 'watcher: (started|unchanged|not armed|read-only)' || true)
[ "$arm_tool_result_count" -eq 1 ] || fail "Pi model re-armed from memory instead of the extension (tool-result count $arm_tool_result_count)"

pid_file=$(find "$HOME_DIR/state" -maxdepth 3 -type f -name pid | head -1)
[ -n "$pid_file" ] || fail "re-armed watcher pid was not recorded"
watcher_pid=$(sed -n '1p' "$pid_file")
arm_pid=$(ps -p "$watcher_pid" -o ppid= | tr -d ' ')
[ -n "$arm_pid" ] || fail "re-armed watcher parent was not live"

"$TMUX" -L "$SOCKET" send-keys -t "$SESSION" -l '/quit'
sleep 1
"$TMUX" -L "$SOCKET" send-keys -t "$SESSION" Enter
wait_for_text "PI_EXIT=0" 60 || fail "Pi did not exit cleanly"
wait_pid_dead "$watcher_pid" || fail "watcher child survived clean Pi exit"
wait_pid_dead "$arm_pid" || fail "arm child survived clean Pi exit"

printf 'ok - Pi %s live E2E covered the Calm working ship, Ahoy first/later messages, legacy transcripts, near misses, and watcher continuity\n' "$PI_VERSION"

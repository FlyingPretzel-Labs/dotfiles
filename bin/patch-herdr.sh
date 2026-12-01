#!/usr/bin/env bash
# patch-herdr.sh — patch the fleet one host at a time, a tab per machine.
#
# Usually started as `pmux`: Patching Terminal Multiplexer. It is a symlink in
# ~/bin pointing here, so `pmux --dry`, `pmux --report` etc. are this script.
#
# It replaced patch-monday.sh (removed 2026-11-23), which patched the fleet
# invisibly behind xargs. Same safety model, same logs and summary format, but
# each machine gets its own Herdr tab that stays put when it is done.
#
# How it behaves:
#   - tab 1 is 'fleet': the whole host list and where the run is up to
#   - when a host starts, a tab opens for it, labelled  ▶ hostname
#   - when it finishes the tab is relabelled  ✓ hostname  or  ✗ hostname
#     and stays open, so you can wander back into it later
#   - then the next host's tab opens, and so on
#
# The tab you are looking at is yours. New tabs only pull focus if you were
# still watching the previous machine — step away to inspect an earlier host and
# the run will not yank you out of it. Come back whenever with prefix+g.
#
# Why a separate Herdr instance: a named session is its own server, its own
# socket and its own runtime state. The patch run cannot collide with your
# day-to-day Herdr workspace, and `herdr session stop patch` can never take your
# normal session down with it.
#
# Getting around:
#   prefix+g        jump to a tab by name — the fastest way back to 'fleet'
#   prefix+n / p    next / previous tab
#   prefix+1..9     the first nine tabs
#   ctrl+1..9       the same without the prefix, if config.toml binds switch_tab
#   ctrl+b d        detach; the run keeps going
#
# On the 'fleet' tab only, three bare keys:
#   s               stop after the host in flight. Never interrupts an upgrade:
#                   the machine being patched finishes and lands in the report,
#                   the rest are never started. The tab relabels to '■ fleet' so
#                   you can see it from anywhere in the tab bar.
#   c               continue after all, while that host is still running.
#   x               close the ✓ tabs (their logs stay on disk).
#
# Failures do not stop the run. A failed host keeps its tab for you to read,
# and lands in the report at the end.
#
# When a host is done its tab hands itself over to the machine: failed hosts drop
# straight into an SSH session so you are already on the box, healthy ones wait
# and ask first. Exit the shell and you are back at a local prompt with the whole
# upgrade still scrolled above you. See --shell.
#
# APPLIES BY DEFAULT. Pass --dry to only *list* pending updates.
# What still stands between you and the fleet: the pre-flight table when a rule
# hits, and the [y/N] after the canary. --yes removes the second one.
#
# Usage:
#   patch-herdr.sh                     # canary -> reboot -> confirm -> fleet
#   patch-herdr.sh --dry               # dry-run: pending updates, canary + fleet
#   patch-herdr.sh --reboot auto       # OVERRIDE: also reboot fleet hosts that need it
#   patch-herdr.sh --no-canary         # skip the canary phase
#   patch-herdr.sh host1 host2         # explicit hosts (no canary, no tags), asks first
#   patch-herdr.sh --attach               # re-attach to a run already going
#   patch-herdr.sh --report               # print the last run's report
#   patch-herdr.sh --stop                 # tear the patch instance down
#                                         (or press q on the fleet tab when done)
#
# Options:
#   --dry               only list pending updates, patch nothing
#   --apply             apply upgrades (the default; kept so old habits still work)
#   --reboot MODE       fleet reboot policy: never (default, cron handles it) | report | auto
#   --no-canary         skip the canary phase
#   --tag TAG           fleet tag (default: tux)
#   --canary-tag TAG    canary tag (default: canary)
#   --session NAME      Herdr session to use (default: patch). Never 'default'.
#   --no-follow         never move focus; you drive the tabs yourself
#   --shell MODE        what a tab does once its host is done:
#                         ask (default) offer a shell; Enter opens one, nothing
#                               else does, and leaving it alone costs nothing
#                         all   open a shell without asking
#                         off   never offer; the tab drops to a local prompt
#   --sound MODE        which notifications make a sound:
#                         end (default) milestones only; a failed host badges
#                               its tab silently
#                         all   also beep once per failed host
#                         off   never make a sound; toasts and badges remain
#   --yes               skip all confirmation prompts
#   --timeout SEC       per-host limit for listing updates (default: 600)
#   --upgrade-timeout SEC  per-host limit for the upgrade itself (default: 3600)
#   --reboot-wait SEC   how long to wait for a canary host to return (default: 420)
#   --no-attach         build the instance and exit without attaching
#   --canary-check CMD  'off' to skip the post-reboot health check (default: on,
#                       which flags a canary that boots into a degraded state)
#   --force             start even if a previous run looks unfinished
#
# Picking up where a run left off — the run directory already knows who finished:
#   --resume            re-run everything that did not complete cleanly
#   --retry-failed      re-run only the hosts that failed (old name --retry-flagged still works)
#   --retry-pending     re-run only the hosts that were never started
#   --from RUNDIR       which run to resume (default: the most recent)
#
#   patch-herdr.sh --retry-failed         # after fixing what the report listed as failed
#   patch-herdr.sh --resume               # after stopping a run with 's'
#
# Special hosts — the rules file:
#   Some machines need a human before certain packages land on them. Those are
#   listed by SSH-config TAG in a private rules file, never by hostname here,
#   because this script lives in a public repo. Default location: next to the
#   SSH config, as 'patch-rules'. One rule per line, fields split by ' | ':
#
#     # tag   | package regex              | action | note                   | afterwards (optional)
#     vpgate  | passenger                  | warn   | tell the VP team       | prod later via mux-vp.sh
#     ipagate | ^(ipa-|389-ds|krb5-server) | pause  | snapshot replicas first |
#
#   Convention: rule tags end in 'gate' and mean "this host has a patch rule",
#   kept apart from group tags like vp or tux that other scripts select on.
#
#   The regex is matched against package names without the arch, and may use
#   '|' itself as long as there are no spaces around it. Actions:
#     warn     patch as usual; listed up front and again in the report
#     pause    paused; after the fleet you are asked: Patch HOST now? [y/N/q]
#     exclude  never patched by this run
#   Before anything is patched — with or without --dry — the fleet hosts carrying a
#   rule tag get a quick check-update, and any hit is shown in one table. Canary
#   hosts are never gated: they are the test boxes. With --yes nobody can answer,
#   so 'pause' becomes 'exclude'. A host that cannot be checked counts as a hit.
#
#   --rules FILE        use this rules file instead of the default
#   --no-rules          ignore the rules file for this run
#
# Prompts: every question is one key and follows apt/dnf/git conventions —
# y/n answer, Enter takes the capital default ([y/N] means Enter = no), q or Esc
# quits, ? lists the keys. After the canary you always get "Patch the N remaining
# hosts? [y/N]", also when a canary failed. The pre-flight prompt offers [w] to
# continue without the canary instead of relaunching with --no-canary.
#
# Each run writes ~/patch-logs/<stamp>-<tag>-herdr/ with report.txt, summary.tsv
# (rc, host, marker, timestamp, mode, phase, elapsed, pending) and a log per
# host. patch-history.sh reads those across weeks: which host keeps failing,
# whose backlog is growing, who quietly dropped out of the runs.
set -uo pipefail

# ── defaults ──────────────────────────────────────────────────────────────────
CFG="${SSH_CONFIG:-/mnt/c/Users/KA3135/.ssh/config}"
RULES_FILE="${PATCH_RULES:-$(dirname "$CFG")/patch-rules}"
SSH_BIN="${SSH_BIN:-ssh.exe}"
SESSION="${HERDR_PATCH_SESSION:-patch}"
APPLY=1; REBOOT="never"; TAG="${TAG:-tux}"; CANARY_TAG="canary"
ASSUME_YES=0; TIMEOUT=600; REBOOT_WAIT=420; DO_CANARY=1; ATTACH=1; FOLLOW=1
RESUME=""; RESUME_DIR=""; CANARY_CHECK="on"; FORCE=0
SHELL_MODE="ask"; SOUND_MODE="end"
MODE="run"; EXPLICIT=()

# ── the remote payload ────────────────────────────────────────────────────────
# This started as a byte-for-byte copy of patch-monday.sh's payload and has since
# moved on: it prints the pending package list, counts only package lines, always
# reports whether a reboot is needed, and captures the dnf transaction id. The
# shared markers still mean the same things, so results stay comparable even
# though the payloads no longer match. Keeping it broadly aligned means a host
# that behaves one way under
# patch-monday.sh behaves the same way here. Reboot is handled by the caller.
read -r -d '' REMOTE_PAYLOAD <<'REMOTE' || true
set -u
APPLY="${1:-0}"; REBOOT="${2:-report}"
if [ "$(id -u)" -ne 0 ]; then S="sudo -n"; else S=""; fi
# RHEL 8+ uses dnf; RHEL 7 (e.g. WebLogic boxes) only has yum.
PM="$(command -v dnf || command -v yum || true)"; PM="${PM##*/}"
[ -n "$PM" ] || { echo "NO_PKG_MGR"; exit 5; }

if [ "$APPLY" != "1" ]; then
  out="$($S "$PM" -q check-update)"; rc=$?   # 100=updates, 0=none, else=error
  if   [ "$rc" -eq 100 ]; then
    # Print what is actually pending. patch-monday.sh only ever emitted the count
    # because nobody could see the output; here the whole point is that you can.
    printf '%s\n' "$out"; echo
    # Count only lines shaped like  name.arch  version  repo. dnf also emits
    # 'Security:' advisory notes, an 'Obsoleting Packages' header and indented
    # continuation lines, and counting those made the number disagree with the
    # list printed directly above it. This is the one place the marker is
    # deliberately not comparable with patch-monday.sh, which counts every
    # non-blank line. Fall back to that if the shape ever stops matching, so an
    # unfamiliar dnf cannot report 0 pending while rc says otherwise.
    _n=$(printf '%s\n' "$out" | grep -cE '^[^[:space:]]+\.[^[:space:]]+[[:space:]]')
    [ "$_n" -gt 0 ] || _n=$(printf '%s\n' "$out" | grep -c .)
    echo "UPDATES_AVAILABLE $_n"
  elif [ "$rc" -eq 0   ]; then echo "UP_TO_DATE"
  else echo "CHECK_ERROR rc=$rc"; exit 3; fi
  exit 0
fi

last_txn() { $S "$PM" history list 2>/dev/null | awk '$1 ~ /^[0-9]+$/ {print $1; exit}'; }
txn_before=$(last_txn)
# The host's own clock, so the caller can ask rpm which packages this upgrade
# installed (INSTALLTIME >= this) without parsing dnf4/dnf5/yum history formats.
echo "UPGRADE_START $(date +%s)"
if [ "$PM" = dnf ]; then $S dnf -y upgrade --refresh; else $S yum -y update; fi; rc=$?
if [ "$rc" -ne 0 ]; then echo "UPGRADE_FAILED rc=$rc"; exit 4; fi
echo "UPGRADE_OK"
# The transaction id is the one artefact worth keeping: it answers "what did
# Monday change on this host" and it is what `dnf history undo` takes when a
# patch breaks something on Tuesday. Only if it is NEW, though: when the upgrade
# had nothing to do, the newest entry is some older run's, and reporting it made
# an untouched host look patched — and made the canary reboot it for nothing.
txn=$(last_txn)
if [ -n "$txn" ] && [ "$txn" = "$txn_before" ]; then echo "NOTHING_TO_DO"
elif [ -n "$txn" ]; then echo "TXN $txn"; fi

nr=2
if command -v needs-restarting >/dev/null 2>&1; then $S needs-restarting -r >/dev/null 2>&1; nr=$?; fi
if [ "$nr" -eq 2 ]; then
  # needs-restarting lives in dnf-utils and is absent on a good part of this
  # fleet, which left those hosts answering REBOOT_UNKNOWN forever. Comparing
  # the running kernel with the newest installed one needs nothing extra and
  # settles the case that actually matters.
  k=$(rpm -q --last kernel-core 2>/dev/null | head -1 | sed 's/^kernel-core-//; s/[[:space:]].*//')
  [ -n "$k" ] || k=$(rpm -q --last kernel 2>/dev/null | head -1 | sed 's/^kernel-//; s/[[:space:]].*//')
  # Only a mismatch is conclusive: a matching kernel does not rule out a library
  # or service that wants restarting, so that stays UNKNOWN rather than claiming
  # a clean bill of health we cannot actually give.
  [ -n "$k" ] && [ "$k" != "$(uname -r)" ] && nr=1
fi
case "$REBOOT" in
  auto) if [ "$nr" -eq 1 ]; then echo "REBOOTING"; ($S systemctl reboot || $S shutdown -r +1) >/dev/null 2>&1 & fi ;;
esac
# Say what we found whatever the policy. 'never' used to print nothing, so the
# fleet asked all 50 hosts whether they needed restarting and binned every
# answer — leaving no way to tell which boxes the midweek cron still owes a
# reboot, or whether it ever did them.
if   [ "$nr" -eq 1 ]; then echo "REBOOT_REQUIRED"
elif [ "$nr" -eq 0 ]; then echo "NO_REBOOT_NEEDED"
else echo "REBOOT_UNKNOWN"; fi
exit 0
REMOTE

classify_sym() {  # XX only if the marker carries a failure token; else OK
  case "$1" in
    *UPGRADE_FAILED*|*CHECK_ERROR*|*NO_PKG_MGR*|*TIMEOUT*|*UNREACHABLE*|*NO_RETURN*|*HOSTKEY*|*SSH_FAILED*|*WORKER_LOST*|*APP_FAILED*|*RESTART_FAILED*|*PRE_FAILED*|*POST_FAILED*|NO_OUTPUT) echo "XX " ;;
    *) echo "OK " ;;
  esac
}

# ── herdr plumbing ────────────────────────────────────────────────────────────
# Every call is pinned to --session. Pane and tab ids like w1:t1 exist in BOTH
# the patch instance and your daily one; an unpinned call would happily open tabs
# in your real workspace. --session is rank 1 in herdr's resolution order, so it
# wins even inside a pane that has HERDR_SOCKET_PATH exported.
hq()  { herdr --session "$SESSION" "$@" 2>/dev/null; }
hqq() { herdr --session "$SESSION" "$@" >/dev/null 2>&1 || true; }

# Herdr only offers none|done|request, so --sound decides which events are
# allowed to make a noise, not which tone they make. The toast and the tab badge
# are never suppressed: silencing something must not cost you the information.
#   $1 the sound this event would play   $2 'host' (per failed host) or 'run'
note() {
  local snd="$1" scope="$2" title="$3" body="${4:-}"
  case "${SOUND_MODE:-end}" in
    off) snd=none ;;
    end) [ "$scope" = host ] && snd=none || : ;;
  esac
  hqq notification show "$title" --body "$body" --sound "$snd"
}

server_running() { hq status 2>/dev/null | grep -qE '^[[:space:]]*status: running'; }

server_start() {
  server_running && return 0
  echo "Starting isolated Herdr instance '$SESSION' ..."
  # setsid --fork, not nohup: the server has to land in its own session and be
  # reparented to init. Backgrounded with & it stays a child of this script,
  # which then blocks in wait() and never returns.
  ( cd "$HOME" && setsid --fork herdr --session "$SESSION" server \
      >"$HOME/.herdr-$SESSION-boot.log" 2>&1 </dev/null )
  local i
  for i in $(seq 1 40); do
    server_running && { echo "  up: $HOME/.config/herdr/sessions/$SESSION/herdr.sock"; return 0; }
    sleep 0.25
  done
  echo "Herdr instance '$SESSION' did not come up. See $HOME/.herdr-$SESSION-boot.log" >&2
  return 1
}

select_hosts() {  # $1 = tag -> first alias of each Host line carrying that tag
  grep -E '^[[:space:]]*Host[[:space:]]' "$CFG" | tr -d '\r' \
    | awk -v tag="$1" '{ for (i=3;i<=NF;i++) if ($i==tag) { print $2; break } }'
}

sanitize() { printf '%s\n' "$1" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9._-' '-' | sed 's/-*$//'; }

# ── app health checks (rules file: 'health | TAG | URL') ──────────────────────
# All hosts carrying TAG form one group of HA partners behind a load balancer.
#   - before anything is patched, every member must answer, or none of the group
#     is patched in this run (patching one while its partner is down is an outage)
#   - after each member is patched, the run waits until it answers again, plus a
#     settle time for the load balancer, before the next host is touched
# The URL is fetched ON the host over ssh (curl to localhost), so it tests the app
# on that very box rather than whichever partner the balancer routes to.
HEALTH_WAIT="${HEALTH_WAIT:-300}"; HEALTH_SETTLE="${HEALTH_SETTLE:-60}"
health_lines() {  # -> TAG<US>URL per health line
  [ -n "${RULES_FILE:-}" ] && [ -r "$RULES_FILE" ] || return 0
  tr -d '\r' <"$RULES_FILE" | awk -F' [|] ' '
    { f=$1; gsub(/^[ \t]+|[ \t]+$/, "", f) }
    f == "health" { t=$2; u=$3; gsub(/^[ \t]+|[ \t]+$/, "", t); gsub(/^[ \t]+|[ \t]+$/, "", u)
                    printf "%s\037%s\n", t, u }'
}
# Service restarts (rules file: 'restart | TAG | package regex | service'). Some
# packages are loaded into a long-running service and change nothing until it is
# restarted — mod_passenger lives inside httpd and its RPM restarts nothing.
restart_for() {  # $1 = host -> "TAG<US>REGEX<US>SERVICE" of its first restart line
  [ -n "${RULES_FILE:-}" ] && [ -r "$RULES_FILE" ] || return 0
  local t r s
  while IFS=$'\037' read -r t r s; do
    select_hosts "$t" | grep -qxF -- "$1" && { printf '%s\037%s\037%s\n' "$t" "$r" "$s"; return 0; }
  done < <(tr -d '\r' <"$RULES_FILE" | awk -F' [|] ' '
    { f=$1; gsub(/^[ \t]+|[ \t]+$/, "", f) }
    f == "restart" { for (i=2;i<=4;i++) gsub(/^[ \t]+|[ \t]+$/, "", $i); printf "%s\037%s\037%s\n", $2, $3, $4 }')
}

# Hooks (rules file: 'pre | TAG | package regex | command' and the same with 'post').
# pre runs on the host before the upgrade, only if a matching package is pending.
# post runs after the upgrade whenever its pre ran — also when the upgrade failed,
# so a host is never left half-prepared (e.g. a config file left unlocked).
# The command is everything after the third ' | ', so it may contain pipes itself.
hook_for() {  # $1 = pre|post, $2 = host -> "TAG<US>REGEX<US>COMMAND"
  [ -n "${RULES_FILE:-}" ] && [ -r "$RULES_FILE" ] || return 0
  local t r c
  while IFS=$'\037' read -r t r c; do
    select_hosts "$t" | grep -qxF -- "$2" && { printf '%s\037%s\037%s\n' "$t" "$r" "$c"; return 0; }
  done < <(tr -d '\r' <"$RULES_FILE" | awk -F' [|] ' -v k="$1" '
    { f=$1; gsub(/^[ \t]+|[ \t]+$/, "", f) }
    f == k { c=$4; for (i=5;i<=NF;i++) c=c " | " $i
             gsub(/^[ \t]+|[ \t]+$/, "", $2); gsub(/^[ \t]+|[ \t]+$/, "", $3); gsub(/^[ \t]+|[ \t]+$/, "", c)
             printf "%s\037%s\037%s\n", $2, $3, c }')
}
pending_names() {  # $1 = host -> names (no arch) of the packages pending right now
  local a; a="$(sanitize "$1")"
  if [ -s "$RUNDIR/preflight/$a.out" ]; then
    cat "$RUNDIR/preflight/$a.out"     # the pre-flight already asked, minutes ago
  else
    timeout "${TIMEOUT:-600}s" "$SSH_BIN" -o BatchMode=yes -o ConnectTimeout=10 -o ClearAllForwardings=yes "$1" \
      bash -s -- 0 report <<<"$REMOTE_PAYLOAD" 2>/dev/null | tr -d '\r'
  fi | grep -E '^[^[:space:]]+\.[^[:space:]]+[[:space:]]' | awk '{print $1}' | sed 's/\.[^.]*$//'
}

health_for() {  # $1 = host -> "TAG<US>URL" of its first health line, or nothing
  local t u
  while IFS=$'\037' read -r t u; do
    select_hosts "$t" | grep -qxF -- "$1" && { printf '%s\037%s\n' "$t" "$u"; return 0; }
  done < <(health_lines)
}
health_probe() {  # $1 = host, $2 = URL -> prints "HTTP<code> <body>"; rc 0 only on 200
  local out code body
  out=$(timeout 30 "$SSH_BIN" -n </dev/null -o BatchMode=yes -o ConnectTimeout=10 -o ClearAllForwardings=yes "$1" \
          "curl -sk -m 10 -w ' HTTP%{http_code}' '$2'" 2>/dev/null | tr -d '\r\n')
  case "$out" in
    *" HTTP"*) code="${out##* HTTP}"; body="${out% HTTP*}" ;;
    *)         code=000; body="(no answer)" ;;
  esac
  printf 'HTTP%s %s\n' "$code" "${body:0:60}"
  [ "$code" = 200 ]
}

# ══════════════════════════════════════════════════════════════════════════════
# WORKER — one host, in its own tab. Args: RUNDIR HOST PHASE
# ══════════════════════════════════════════════════════════════════════════════
if [ "${1:-}" = "--worker" ]; then
  RUNDIR="$2"; HOST="$3"; PHASE="$4"
  # shellcheck source=/dev/null
  . "$RUNDIR/run.env"
  AGENT="$(sanitize "$HOST")"
  SRC="patch:$AGENT"
  LOG="$RUNDIR/logs/${HOST//\//_}.log"
  PANE="${HERDR_PANE_ID:-}"

  say()   { printf '\033[1;36m» %s\033[0m\n' "$*"; }
  state() { [ -n "$PANE" ] && hqq pane report-agent "$PANE" --source "$SRC" --agent "$AGENT" --state "$1" ${2:+--message "$2"}; }
  tok()   { [ -n "$PANE" ] && hqq pane report-metadata "$PANE" --source "$SRC" "$@"; }
  phase_file() { printf '%s\n' "$1" >"$RUNDIR/state/$AGENT.phase"; }

  STARTED=$(date +%s)
  printf '\033[1;7m %s \033[0m  %s\n\n' "$HOST" "$([ "$APPLY" = 1 ] && echo 'upgrade' || echo 'check for updates')"
  state working; tok --token host="$HOST" --token phase="$([ "$APPLY" = 1 ] && echo upgrade || echo check)" \
      --state-label working="$([ "$APPLY" = 1 ] && echo upgrading || echo checking)"
  phase_file running

  # pre hook (see hook_for). Its output goes to a side log, because the upgrade
  # below starts the main log afresh.
  HOOKLOG="$RUNDIR/logs/${HOST//\//_}.hooks.log"
  run_hook() {
    timeout 120 "$SSH_BIN" -n </dev/null -o BatchMode=yes -o ConnectTimeout=10 -o ClearAllForwardings=yes "$HOST" "$1" 2>&1 \
      | tr -d '\r' | tee -a "$HOOKLOG"
    return "${PIPESTATUS[0]}"
  }
  PRE_RAN=0; PRE_TXT=""
  if [ "$APPLY" = 1 ] && [ "$PHASE" != canary ]; then
    IFS=$'\037' read -r _ptag _pre _pcmd <<<"$(hook_for pre "$HOST")"
    if [ -n "${_pcmd:-}" ]; then
      _pmatch=$(pending_names "$HOST" | grep -E -- "$_pre" | sort -u | paste -sd' ' -)
      if [ -n "$_pmatch" ]; then
        say "pre ($_pmatch pending): $_pcmd"
        if run_hook "$_pcmd"; then PRE_TXT=PRE_OK; else PRE_TXT=PRE_FAILED; fi
        PRE_RAN=1
      fi
    fi
  fi

  if [ "$PRE_TXT" = PRE_FAILED ]; then
    # Upgrading after a failed preparation is how a host ends up half-patched.
    say "pre hook failed — not upgrading $HOST"
    : >"$LOG"; rc=0
  else
  # ClearAllForwardings: your Host * block sets a RemoteForward that this
  # connection has no use for, and it warns on every single host otherwise.
  # Two limits: listing updates takes seconds (TIMEOUT), an upgrade can take
  # well over ten minutes. Cutting the connection mid-transaction is the worst
  # thing this script could do (2026-12-01: a web frontend was cut 6 s after dnf ended),
  # so the upgrade limit only exists to catch a dead, hung connection.
  _lim=$TIMEOUT; [ "$APPLY" = 1 ] && _lim=${UPGRADE_TIMEOUT:-3600}
  timeout "${_lim}s" "$SSH_BIN" -o BatchMode=yes -o ConnectTimeout=10 \
    -o ClearAllForwardings=yes "$HOST" \
    bash -s -- "$APPLY" "$REBOOT" <<<"$REMOTE_PAYLOAD" 2>&1 | tee "$LOG"
  rc=${PIPESTATUS[0]}
  fi

  marker=$(grep -hoE 'UPDATES_AVAILABLE [0-9]+|UP_TO_DATE|UPGRADE_OK|UPGRADE_FAILED rc=[0-9]+|CHECK_ERROR rc=[0-9]+|NO_PKG_MGR|REBOOT_REQUIRED|REBOOTING|NO_REBOOT_NEEDED|REBOOT_UNKNOWN|NOTHING_TO_DO|TXN [0-9]+' "$LOG" 2>/dev/null | paste -sd, -)
  if [ "$rc" -eq 124 ]; then
    marker="TIMEOUT"
  elif [ -z "$marker" ]; then
    [ "$rc" -ne 0 ] && marker="UNREACHABLE rc=$rc"
  elif [ "$rc" -ne 0 ]; then
    # The host said something AND the command still exited non-zero. The marker
    # used to win outright and the exit code was dropped, so a connection that
    # died after printing UPGRADE_OK was reported as a clean success.
    #
    # But 3, 4 and 5 are the payload's OWN exits for CHECK_ERROR, UPGRADE_FAILED
    # and NO_PKG_MGR. Those are the remote script reporting itself, not a
    # transport failure, and the marker already says so — adding SSH_FAILED to
    # them just invents a second, wrong explanation for the same event.
    case "$rc" in
      3|4|5) : ;;
      *)     marker="$marker,SSH_FAILED rc=$rc" ;;
    esac
  fi
  marker="${marker:-NO_OUTPUT}"

  # post hook: always after a pre, whatever the upgrade did.
  if [ "$PRE_RAN" = 1 ]; then
    [ "$PRE_TXT" = PRE_FAILED ] && { marker="PRE_FAILED"; rc=1; } || marker="$marker,$PRE_TXT"
    IFS=$'\037' read -r _qtag _qre _qcmd <<<"$(hook_for post "$HOST")"
    if [ -n "${_qcmd:-}" ]; then
      echo; say "post: $_qcmd"
      if run_hook "$_qcmd"; then marker="$marker,POST_OK"
      else marker="$marker,POST_FAILED"; rc=1; say "post hook failed — look at $HOOKLOG"; fi
    fi
  fi

  # A changed host key looks like a generic connection failure unless you name it.
  # It is common enough on a fleet that gets rebuilt or re-addressed to be worth
  # calling out by name, with the fix, instead of leaving you to read ssh's shouting.
  if grep -q 'REMOTE HOST IDENTIFICATION HAS CHANGED' "$LOG" 2>/dev/null; then
    marker="HOSTKEY_CHANGED"
    printf '\n\033[1;33m» %s presented a different host key than the one on file.\033[0m\n' "$HOST"
    grep -E 'Offending .*key in' "$LOG" 2>/dev/null | sed 's/^/  /'
    # ssh stores keys under the real hostname, not the config alias, so take the
    # name out of ssh's own message rather than guessing from $HOST.
    _hk=$(sed -n 's/^Host key for \([^ ]*\) has changed.*/\1/p' "$LOG" 2>/dev/null | head -1)
    printf '  If you know why it changed (rebuild, new IP), drop the old key and re-run:\n'
    printf '      ssh-keygen.exe -R %s\n' "${_hk:-$HOST}"
    printf '  If you do not know why, stop and find out before patching this host.\n'
  elif grep -q 'Host key verification failed' "$LOG" 2>/dev/null; then
    # The same ssh message covers the opposite problem: a host that is simply not
    # in known_hosts yet cannot be accepted interactively under BatchMode, so it
    # fails here too. Telling you to remove a key that was never there only wastes
    # your time, and the two situations want opposite responses.
    marker="HOSTKEY_UNKNOWN"
    printf '\n\033[1;33m» %s is not in known_hosts, and BatchMode cannot ask you to accept it.\033[0m\n' "$HOST"
    printf '  Check the fingerprint against the host, then accept it once:\n'
    printf '      ssh.exe -o StrictHostKeyChecking=ask %s true\n' "$HOST"
    printf '  Do not just say yes — verifying the key is the whole point of the check.\n'
  fi

  # Canary hosts reboot here, in view, and we wait for them to come back — but
  # only when there is something to prove. If the upgrade installed nothing and
  # no earlier reboot is still owed, a reboot tests nothing new.
  canary_reboot=1
  case "$marker" in *NOTHING_TO_DO*) case "$marker" in *REBOOT_REQUIRED*) : ;; *) canary_reboot=0 ;; esac ;; esac
  if [ "$PHASE" = canary ] && [ "$APPLY" = 1 ] && [ "$canary_reboot" = 0 ]; then
    echo; say "$HOST had nothing to install and owes no reboot — not rebooting it"
  fi
  if [ "$PHASE" = canary ] && [ "$APPLY" = 1 ] && [ "$canary_reboot" = 1 ] && [ "$(classify_sym "$marker")" = "OK " ]; then
    tok --token phase=rebooting; phase_file rebooting
    echo; say "rebooting $HOST, waiting up to ${REBOOT_WAIT}s for it to return"
    # Answering SSH is not proof of a reboot. If sudo refuses, or the box takes
    # longer than the sleep to stop sshd, it never went down and the old check
    # still called it BACK_UP — and that is the gate that authorises the fleet.
    # boot_id is regenerated by the kernel on every boot, so comparing it is
    # actual evidence rather than an inference from uptime.
    bid_pre=$("$SSH_BIN" -n </dev/null -o BatchMode=yes -o ConnectTimeout=10 "$HOST" \
                'cat /proc/sys/kernel/random/boot_id' 2>/dev/null | tr -d '\r' | head -1)
    "$SSH_BIN" -n </dev/null -o BatchMode=yes -o ConnectTimeout=10 "$HOST" \
      'sudo -n systemctl reboot || sudo -n shutdown -r now' >/dev/null 2>&1 || true
    sleep 15
    deadline=$(( $(date +%s) + REBOOT_WAIT )); back=0
    while [ "$(date +%s)" -lt "$deadline" ]; do
      bid_now=$("$SSH_BIN" -n </dev/null -o BatchMode=yes -o ConnectTimeout=5 "$HOST" \
                  'cat /proc/sys/kernel/random/boot_id' 2>/dev/null | tr -d '\r' | head -1)
      if [ -n "$bid_now" ]; then
        if [ -z "$bid_pre" ]; then back=2; break; fi          # could not read it before; cannot prove either way
        [ "$bid_now" != "$bid_pre" ] && { back=1; break; }
      fi
      printf '.'; sleep 10
    done
    echo
    # Back up is not the same as well. A box that boots into a degraded state
    # with failed units is exactly the thing a canary exists to catch, and
    # "ssh answered" cannot see it.
    if [ "$back" = 1 ] && [ "${CANARY_CHECK:-on}" != off ]; then
      _hh=$("$SSH_BIN" -n </dev/null -o BatchMode=yes -o ConnectTimeout=10 "$HOST" \
              'systemctl is-system-running 2>/dev/null' 2>/dev/null | tr -d '\r' | head -1)
      case "$_hh" in
        running) marker="$marker,HEALTHY" ;;
        "")      marker="$marker,HEALTH_UNKNOWN"; say "$HOST came back; could not read its system state" ;;
        *)       marker="$marker,UNHEALTHY=$_hh"
                 # Reported, not failed. A degraded test box is a judgement call —
                 # it surfaces at the confirm gate and you decide there.
                 say "$HOST came back but systemd reports '$_hh' — look before releasing the fleet" ;;
      esac
    fi
    case "$back" in
      1) marker="$marker,BACK_UP"; say "$HOST rebooted and is back up" ;;
      2) marker="$marker,REBOOT_UNVERIFIED"; say "$HOST is reachable, but its boot id could not be read — reboot not proven" ;;
      *) if [ -n "$bid_pre" ]; then
           marker="$marker,NO_RETURN"; rc=1
           say "$HOST never changed boot id within ${REBOOT_WAIT}s — it did not reboot"
         else
           marker="$marker,NO_RETURN"; rc=1
           say "$HOST did NOT return within ${REBOOT_WAIT}s"
         fi ;;
    esac
  fi

  # Service restart (see restart_for), before the health check so the check sees
  # the restarted service. Only when this upgrade really installed a matching
  # package: rpm's INSTALLTIME against the UPGRADE_START the payload printed.
  if [ "$APPLY" = 1 ] && [ "$PHASE" != canary ] && [ "$(classify_sym "$marker")" = "OK " ]; then
    IFS=$'\037' read -r _rtag _rre _rsvc <<<"$(restart_for "$HOST")"
    _rstart=$(grep -oE 'UPGRADE_START [0-9]+' "$LOG" 2>/dev/null | awk '{print $2}' | head -1)
    if [ -n "${_rsvc:-}" ] && [ -n "$_rstart" ]; then
      _rchg=$("$SSH_BIN" -n </dev/null -o BatchMode=yes -o ConnectTimeout=10 -o ClearAllForwardings=yes "$HOST" \
                "rpm -qa --qf '%{INSTALLTIME} %{NAME}\n'" 2>/dev/null | tr -d '\r' \
              | awk -v s="$_rstart" '$1 >= s {print $2}' | grep -E -- "$_rre" | sort -u | paste -sd' ' -)
      if [ -n "$_rchg" ]; then
        _rsum="$(printf '%s\n' $_rchg | grep -oE -- "$_rre" | sed 's/[-_.]$//' | sort -u | paste -sd' ' -)"
        echo; say "$_rsum changed ($(printf '%s\n' $_rchg | wc -l) packages) — restarting $_rsvc"
        _rout=$("$SSH_BIN" -n </dev/null -o BatchMode=yes -o ConnectTimeout=10 -o ClearAllForwardings=yes "$HOST" \
                  "sudo -n systemctl restart '$_rsvc' && systemctl is-active '$_rsvc'" 2>&1 | tr -d '\r' | tail -1)
        if [ "$_rout" = active ]; then
          marker="$marker,RESTARTED=$_rsvc"; say "$_rsvc is active again"
        else
          marker="$marker,RESTART_FAILED=$_rsvc"; rc=1
          say "$_rsvc restart failed: $_rout"
        fi
      fi
    fi
  fi

  # App health check (see health_lines). The result is written only after it,
  # so the run cannot move on to this host's HA partner while this one is still
  # coming back. Canary hosts have no app to check.
  if [ "$APPLY" = 1 ] && [ "$PHASE" != canary ] && [ "$(classify_sym "$marker")" = "OK " ]; then
    IFS=$'\037' read -r _htag _hurl <<<"$(health_for "$HOST")"
    if [ -n "${_hurl:-}" ]; then
      tok --token phase=health-check
      echo; say "app health check: $_hurl (up to ${HEALTH_WAIT}s)"
      _hdl=$(( $(date +%s) + HEALTH_WAIT )); _hok=0
      while :; do
        if _hres=$(health_probe "$HOST" "$_hurl"); then _hok=1; fi
        printf '  %s  %s\n' "$(date +%H:%M:%S)" "$_hres"
        [ "$_hok" = 1 ] && break
        [ "$(date +%s)" -ge "$_hdl" ] && break
        sleep 10
      done
      if [ "$_hok" = 1 ]; then
        say "app answers — waiting ${HEALTH_SETTLE}s so the load balancer sees it too"
        sleep "$HEALTH_SETTLE"
        marker="$marker,APP_OK"
      else
        marker="$marker,APP_FAILED=${_hres%% *}"; rc=1
        say "app did not answer 200 within ${HEALTH_WAIT}s — its partners in '$_htag' will not be patched without asking"
      fi
    fi
  fi

  # On a dry run, keep the pending set rather than only its count. It is the
  # difference between "47 packages" and being able to see, next week, which 47.
  if [ "$APPLY" != 1 ]; then
    mkdir -p "$RUNDIR/pending"
    grep -E '^[^[:space:]]+\.[^[:space:]]+[[:space:]]' "$LOG" 2>/dev/null >"$RUNDIR/pending/$AGENT.txt" || true
  fi

  # summary.tsv v2. The first three columns are unchanged so anything that read
  # the old format still works; everything after them is what makes a run
  # comparable with the ones before it.
  _pend=""
  case "$marker" in *UPDATES_AVAILABLE*) _pend="${marker#*UPDATES_AVAILABLE }"; _pend="${_pend%%,*}" ;; esac
  case "$marker" in *UP_TO_DATE*) _pend=0 ;; esac
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$rc" "$HOST" "$marker" "$(date -Is)" \
    "$([ "$APPLY" = 1 ] && echo apply || echo dry)" "$PHASE" \
    "$(( $(date +%s) - STARTED ))" "$_pend" >>"$RUNDIR/summary.tsv"
  # tmp-then-rename: a reader that caught the plain redirect between create and
  # write saw an empty marker, and an empty marker classifies as OK.
  printf '%s\t%s\n' "$rc" "$marker" >"$RUNDIR/state/$AGENT.done.tmp"
  mv -f "$RUNDIR/state/$AGENT.done.tmp" "$RUNDIR/state/$AGENT.done"

  if [ "$(classify_sym "$marker")" = "OK " ]; then
    OK=1
    # The sidebar shows the state label, so put the result there: a row then
    # reads '✓ host · UP_TO_DATE' rather than repeating the word 'done' twice.
    state idle; tok --token phase=done --state-label idle="$marker" --state-label done="$marker"; phase_file ok
    printf '\n\033[1;32m✓ %s — %s\033[0m\n' "$HOST" "$marker"
  else
    OK=0
    # 'blocked' is herdr's attention state: it badges this pane and its tab, so a
    # flagged host is visible in the tab bar without opening it.
    state blocked "$marker"; tok --token phase=FAILED; phase_file failed
    # report-agent --message is accepted but displayed nowhere. A state label is
    # what the sidebar actually renders under the host, so the marker is legible
    # without opening the tab.
    tok --state-label "blocked=$marker"
    printf '\n\033[1;31m✗ %s — %s\033[0m\n' "$HOST" "$marker"
    note request host "Patch failed: $HOST" "$marker"
  fi
  printf '\033[2mlog: %s\033[0m\n' "$LOG"

  # ── hand the tab over to the machine itself ──
  # The orchestrator has already written the done-file above, so the run moves on
  # to the next host no matter what happens here. This tab is yours from now on.
  open_shell() {
    printf '\n\033[1;36m» opening a shell on %s — exit to come back here\033[0m\n\n' "$HOST"
    # No BatchMode: this one is meant to be interactive. exec so that leaving the
    # shell drops you back to the local prompt with the upgrade still scrolled above.
    exec "$SSH_BIN" -t "$HOST"
  }
  ask_shell() {
    local k
    printf '\n'
    while :; do
      printf '\033[2mEnter  open a shell on %s   q  leave it\033[0m ' "$HOST"
      # One key, no Enter, and Enter is the only thing that connects. A stray
      # keystroke in a tab you only came back to read should not log you in.
      # EOF counts as a refusal too, for the same reason.
      read -rsn1 k || { printf '\n'; return 0; }
      case "$k" in
        '')             printf '\n'; open_shell ;;
        q|Q|n|N|$'\e')  printf '\n'; return 0 ;;
        *)              printf '\r\033[2K' ;;   # unknown key: redraw and ask again
      esac
    done
  }
  case "${SHELL_MODE:-ask}" in
    off) : ;;
    all) open_shell ;;
    # Default. Nothing connects on its own, including a host that failed: the tab
    # waits, and Enter is the only thing that opens a session on the machine.
    *)   ask_shell ;;
  esac
  exit 0
fi

# ══════════════════════════════════════════════════════════════════════════════
# CONTROL — the 'fleet' tab. Opens a tab per host and keeps the overview.
# ══════════════════════════════════════════════════════════════════════════════
if [ "${1:-}" = "--control" ]; then
  RUNDIR="$2"
  # shellcheck source=/dev/null
  . "$RUNDIR/run.env"
  CTRL_PANE="${HERDR_PANE_ID:-}"

  mapfile -t CANARY < "$RUNDIR/hosts-canary"
  mapfile -t FLEET  < "$RUNDIR/hosts-fleet"
  ALL=("${CANARY[@]+"${CANARY[@]}"}" "${FLEET[@]}")
  CUR_IDX=0; LAST_TAB=""; CUR_START=0; DUR=(); declare -A TABOF=()
  MODE_TXT="$([ "$APPLY" = 1 ] && echo "APPLY reboot=$REBOOT" || echo "DRY-RUN")"
  # Sanitizing a hostname costs three forks. At 51 hosts, redrawing twice a second
  # meant hundreds of processes per frame and the fleet view never finished
  # painting. Do it once, here.
  SAN=(); for _h in "${ALL[@]}"; do SAN+=("$(sanitize "$_h")"); done

  host_state() {  # $1 = sanitized name
    if [ -f "$RUNDIR/state/$1.done" ]; then
      IFS=$'\t' read -r _rc _m <"$RUNDIR/state/$1.done"
      [ "$(classify_sym "$_m")" = "OK " ] && echo ok || echo failed
    else
      case "$(cat "$RUNDIR/state/$1.phase" 2>/dev/null)" in
        running)   echo running ;;
        rebooting) echo reboot ;;
        skipped|excluded|held) echo skipped ;;
        *)         echo pending ;;
      esac
    fi
  }

  # While no client is attached herdr sizes every pane PTY to the 120x40 headless
  # fallback, so tput/stty report the fallback rather than this pane's real
  # rectangle. Ask herdr for the rect instead; it is right whether attached or
  # not, and it tracks the window as you resize it.
  geom() {
    hq pane layout --pane "$CTRL_PANE" 2>/dev/null | python3 -c '
import json,sys
try:
    l = json.load(sys.stdin)["result"]["layout"]
    me = sys.argv[1]
    for p in l["panes"]:
        if p["pane_id"] == me:
            print(p["rect"]["width"], p["rect"]["height"]); break
    else:
        print(80, 40)
except Exception:
    print(80, 40)
' "$CTRL_PANE" 2>/dev/null || echo "80 40"
  }

  focused_tab() {
    hq tab list 2>/dev/null | python3 -c '
import json,sys
try:
    for t in json.load(sys.stdin)["result"]["tabs"]:
        if t.get("focused"): print(t["tab_id"]); break
except Exception:
    pass' 2>/dev/null
  }

  # Sets $ST for host index $1 using only builtins — no subshell, no fork.
  ST=""
  set_state() {
    local a="${SAN[$1]}" _rc _m _p
    if [ -f "$RUNDIR/state/$a.done" ]; then
      IFS=$'\t' read -r _rc _m <"$RUNDIR/state/$a.done"
      case "$_m" in
        *UPGRADE_FAILED*|*CHECK_ERROR*|*NO_PKG_MGR*|*TIMEOUT*|*UNREACHABLE*|*NO_RETURN*|*HOSTKEY*|*SSH_FAILED*|*WORKER_LOST*|*APP_FAILED*|*RESTART_FAILED*|*PRE_FAILED*|*POST_FAILED*|NO_OUTPUT) ST=failed ;;
        *) ST=ok ;;
      esac
    else
      _p=""; [ -f "$RUNDIR/state/$a.phase" ] && read -r _p <"$RUNDIR/state/$a.phase"
      case "$_p" in
        running)   ST=running ;;
        rebooting) ST=reboot ;;
        skipped|excluded) ST=skipped ;;
        held)      ST=held ;;
        *)         ST=pending ;;
      esac
    fi
  }

  # geom() shells out to herdr; once every few seconds is plenty for a resize.
  GEOM_TICK=0; G_COLS=80; G_ROWS=40
  refresh_geom() {
    if [ $(( GEOM_TICK % 10 )) -eq 0 ]; then
      read -r G_COLS G_ROWS <<<"$(geom)"
      [ -z "${G_COLS:-}" ] && G_COLS=80
      [ -z "${G_ROWS:-}" ] && G_ROWS=40
    fi
    GEOM_TICK=$((GEOM_TICK+1))
  }

  render() {
    local cols rows avail n colw ncols need start i r c idx sym col out line
    local done_n=0 ok_n=0 bad_n=0 rule per stopbar='' hint el='' secs avg t d
    refresh_geom
    cols=$G_COLS; rows=$G_ROWS
    avail=$(( rows - 6 )); [ "$avail" -lt 3 ] && avail=3
    n=${#ALL[@]}
    colw=26; ncols=$(( cols / colw )); [ "$ncols" -lt 1 ] && ncols=1
    need=$(( (n + ncols - 1) / ncols ))
    start=0
    if [ "$need" -gt "$avail" ]; then
      per=$(( avail * ncols ))
      start=$(( (CUR_IDX / per) * per )); need=$avail
    fi

    # One pass for the tallies, reusing the fork-free lookup.
    local -a states=()
    for (( i=0; i<n; i++ )); do
      set_state "$i"; states[$i]="$ST"
      case "$ST" in
        ok)     ok_n=$((ok_n+1));  done_n=$((done_n+1)) ;;
        failed) bad_n=$((bad_n+1)); done_n=$((done_n+1)) ;;
      esac
    done

    printf -v rule '%*s' "$((cols-1))" ''; rule="${rule// /-}"
    # A host with nothing to say looks identical to a hung one. On the dry run
    # the single broken host took 123s against a 9s median and nothing on screen
    # said so, so show the clock and shout once it is well past the average.
    if [ "${CUR_START:-0}" -gt 0 ]; then
      secs=$(( ${EPOCHSECONDS:-0} - CUR_START ))
      avg=0
      if [ "${#DUR[@]}" -gt 0 ]; then
        t=0; for d in "${DUR[@]}"; do t=$((t+d)); done; avg=$(( t / ${#DUR[@]} ))
      fi
      if [ "$avg" -gt 0 ] && [ "$secs" -gt $(( avg * 3 )) ] && [ "$secs" -gt 30 ]; then
        printf -v el '   \033[1;33m%dm%02ds — %dx the average\033[0m' $((secs/60)) $((secs%60)) $((secs/avg))
      else
        printf -v el '   \033[2m%dm%02ds\033[0m' $((secs/60)) $((secs%60))
      fi
    fi
    [ "${STOP:-0}" = 1 ] && stopbar=$'   \033[1;33m■ STOPPING — finishing the host in flight\033[0m'
    out=$(printf '\033[1m patch · %s\033[0m   %s   \033[2m%d/%d · ok %d · failed %d\033[0m%s\n%s\n' \
                 "$TAG" "$MODE_TXT" "$done_n" "$n" "$ok_n" "$bad_n" "$el$stopbar" "$rule")
    for (( r=0; r<need; r++ )); do
      line=' '
      for (( c=0; c<ncols; c++ )); do
        idx=$(( start + c*need + r ))
        [ "$idx" -ge "$n" ] && continue
        case "${states[$idx]}" in
          ok)      sym='✓'; col='32'   ;;
          failed)  sym='✗'; col='1;31' ;;
          running) sym='▶'; col='1;36' ;;
          reboot)  sym='↻'; col='1;33' ;;
          skipped) sym='–'; col='2'    ;;
          held)    sym='⏸'; col='1;33' ;;
          *)       sym='·'; col='2'    ;;
        esac
        printf -v line '%s\033[%sm%s %-*s\033[0m' "$line" "$col" "$sym" $((colw-3)) "${ALL[$idx]:0:$((colw-3))}"
      done
      out="$out"$'\n'"$line"
    done
    hint="s stop after this host · x close the ✓ tabs · ctrl+1 back here · ctrl+b d detach"
    [ "${STOP:-0}" = 1 ] && hint="■ stopping once this host lands · c continue after all · ctrl+1 back here · ctrl+b d detach"
    out="$out"$'\n'"$rule"$'\n'" "$'\033[2m'"$hint"$'\033[0m'
    # The counters only exist on this tab otherwise. On the workspace row they
    # are legible from inside any host tab, which is where you actually are.
    if [ $(( GEOM_TICK % 5 )) -eq 0 ]; then
      hqq workspace report-metadata "$WS" --source patch \
          --token done="$done_n" --token total="$n" --token flagged="$bad_n"
    fi
    # Paint in one write so a slow frame never shows half a screen.
    printf '\033[H\033[2J%s\n' "$out"
  }

  # ── the stop key ──────────────────────────────────────────────────────────
  # The fleet tab's stdin belongs to this process, so a bare keypress here is
  # the control surface. 's' never interrupts anything: it sets a flag that is
  # read between hosts, so the machine currently being patched always finishes
  # its upgrade and writes its result. Killing an ssh mid-transaction is how you
  # get a half-applied rpm set, and no key should be able to do that by accident.
  STOP=0
  # An arrow key is three bytes (ESC [ C) and a function key often ESC O S, and
  # the last byte of both is a plain letter. Reading one byte at a time saw that
  # letter on its own, so Right-arrow read as 'c' and silently cancelled a stop.
  # Call this the moment you read an ESC, and the rest of the sequence goes with it.
  swallow_escape() {
    local a b
    IFS= read -rsn1 -t 0.01 a || return 0
    case "$a" in
      '[') while IFS= read -rsn1 -t 0.01 b; do
             case "$b" in [0-9\;]) continue ;; *) break ;; esac
           done ;;
      O)   IFS= read -rsn1 -t 0.01 b || true ;;
    esac
  }

  # ── the key grammar ───────────────────────────────────────────────────────
  # Every prompt in this script follows the same rules, taken from apt, dnf, git
  # and less rather than invented here (see cli-prompt-conventions-research):
  #   y / n     answer a question that names its action
  #   Enter     takes the default shown in capitals ([y/N] → no). Where no
  #             default is shown, Enter does nothing.
  #   q, Esc    quit this question; never starts anything
  #   c         continue          s   stop after the host in flight (fleet tab)
  #   x         close the ✓ tabs  ?   list the keys of the current prompt
  #   anything else is ignored, never guessed.
  # read_key sets KEY to the key pressed, ENTER for Enter, q for a bare Esc or
  # end of input, and SEQ for an arrow/function key (which callers ignore).
  read_key() {
    local k
    KEY_EOF=0
    if ! IFS= read -rsn1 k; then KEY=q; KEY_EOF=1; return; fi
    if [ "$k" = $'\e' ]; then
      # A real Esc arrives alone; an arrow key brings more bytes right behind it.
      if IFS= read -rsn1 -t 0.01 k; then
        case "$k" in
          '[') while IFS= read -rsn1 -t 0.01 k; do case "$k" in [0-9\;]) continue ;; *) break ;; esac; done ;;
          O)   IFS= read -rsn1 -t 0.01 k || true ;;
        esac
        KEY=SEQ
      else
        KEY=q
      fi
    elif [ -z "$k" ]; then
      KEY=ENTER
    else
      KEY="$k"
    fi
  }

  drain_keys() {
    local k
    while IFS= read -rsn1 -t 0.01 k; do
      if [ "$k" = $'\e' ]; then swallow_escape; continue; fi
      case "$k" in
        s|S)
          if [ "$STOP" = 0 ]; then
            STOP=1
            # Relabel the control tab as well as painting the banner: you may
            # well press 's' and then wander off into a host tab, and from in
            # there the tab bar is the only thing you can see.
            hqq tab rename "$CTRL_TAB" "■ fleet"
            render
          fi
          ;;
        x|X)
          # x as in tmux's close key; h is help in less, so it is not used here.
          # Every tab stays open by design — you asked for that and it is right.
          # But once 40 of them are ticks, the handful that matter are buried, so
          # this clears the clean ones out of the tab bar on demand. Their logs
          # are on disk; only the pane scrollback goes.
          close_healthy
          ;;
        c|C)
          # Only meaningful while the host in flight is still running: once it
          # lands, run_phase has already acted on the flag and gone.
          if [ "$STOP" = 1 ]; then
            STOP=0
            hqq tab rename "$CTRL_TAB" "fleet"
            render
          fi
          ;;
      esac
    done
  }

  close_healthy() {
    local i a n=0
    for (( i=0; i<${#ALL[@]}; i++ )); do
      a="${SAN[$i]}"
      [ -n "${TABOF[$a]:-}" ] || continue
      set_state "$i"
      [ "$ST" = ok ] || continue
      hqq tab close "${TABOF[$a]}"
      unset "TABOF[$a]"
      n=$((n+1))
    done
    CLOSED=$(( ${CLOSED:-0} + n ))
    render
  }

  # One host: open its tab, run it there, relabel when it lands.
  run_host() {
    local h="$1" ph="$2" a created tab pane before follow rc marker
    a="$(sanitize "$h")"
    # Follow only if you were still watching the previous machine. If you have
    # wandered off to read an earlier host, stay where you are.
    before="$(focused_tab)"
    follow=0
    if [ "$FOLLOW" = 1 ]; then
      if [ -z "$LAST_TAB" ] || [ "$before" = "$LAST_TAB" ]; then follow=1; fi
    fi

    CUR_START=${EPOCHSECONDS:-0}
    created=$(hq tab create --workspace "$WS" --label "▶ $h" --no-focus)
    tab=$(printf  '%s' "$created" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["root_pane"]["tab_id"])' 2>/dev/null)
    pane=$(printf '%s' "$created" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["root_pane"]["pane_id"])' 2>/dev/null)
    [ -n "$pane" ] || { echo "could not open a tab for $h" >&2; return 1; }

    hqq pane run "$pane" "$(printf '%q' "$SELF") --worker $(printf '%q' "$RUNDIR") $(printf '%q' "$h") $ph"
    [ "$follow" = 1 ] && hqq tab focus "$tab"
    TABOF["$a"]="$tab"
    LAST_TAB="$tab"

    local ticks=0
    while [ ! -f "$RUNDIR/state/$a.done" ]; do
      drain_keys; render; sleep 1
      ticks=$((ticks+1))
      # If the worker's pane is gone and no result was written, nothing will ever
      # write one and this loop would spin until you noticed. Closing a host tab
      # used to deadlock the whole run, and 's' could not rescue it because the
      # flag is only read once a host lands. Checked every 10s, not every second,
      # because `pane get` is a round trip to the server.
      if [ $(( ticks % 10 )) -eq 0 ] && [ ! -f "$RUNDIR/state/$a.done" ]; then
        if ! hq pane get "$pane" 2>/dev/null | grep -q '"pane_id"'; then
          printf '1\tWORKER_LOST\n' >"$RUNDIR/state/$a.done.tmp"
          mv -f "$RUNDIR/state/$a.done.tmp" "$RUNDIR/state/$a.done"
          printf 'failed\n' >"$RUNDIR/state/$a.phase"
        fi
      fi
    done
    DUR+=( $(( ${EPOCHSECONDS:-0} - CUR_START )) ); CUR_START=0
    IFS=$'\t' read -r rc marker <"$RUNDIR/state/$a.done"
    if [ "$(classify_sym "$marker")" = "OK " ]; then
      hqq tab rename "$tab" "✓ $h"; render; return 0
    else
      hqq tab rename "$tab" "✗ $h"; render; return 1
    fi
  }

  run_phase() {  # $1 = phase label, rest = hosts. Returns number flagged.
    local ph="$1"; shift
    local hosts=("$@") h i j fails=0 _ht _hu
    for (( j=0; j<${#hosts[@]}; j++ )); do
      h="${hosts[$j]}"
      CUR_IDX=0
      for i in "${!ALL[@]}"; do [ "${ALL[$i]}" = "$h" ] && CUR_IDX=$i && break; done
      _ht=""; [ "$ph" = fleet ] && IFS=$'\037' read -r _ht _hu <<<"$(health_for "$h")"
      # A partner of a host whose app did not come back: never touched silently.
      if [ -n "$_ht" ] && [ -n "${SKIPGRP[$_ht]:-}" ]; then
        set_phase "$h" excluded; render; continue
      fi
      run_host "$h" "$ph" || fails=$((fails+1))
      if [ -n "$_ht" ] && grep -qE 'APP_FAILED|RESTART_FAILED' "$RUNDIR/state/$(sanitize "$h").done" 2>/dev/null; then
        app_failed "$h" "$_ht"
      fi
      # Checked here, after the host has landed: that is what makes 's' safe.
      drain_keys
      if [ "$STOP" = 1 ]; then
        [ $((j+1)) -lt ${#hosts[@]} ] && mark_skipped "${hosts[@]:$((j+1))}"
        render
        break
      fi
    done
    return "$fails"
  }

  # $1 = host whose app check failed, $2 = its health group. Asks whether the
  # rest of the group may still be patched; with --yes, or on no, it may not.
  declare -A SKIPGRP=()
  app_failed() {
    local m _x
    note request run "App down: $1" "health check failed after patching"
    if [ "$ASSUME_YES" = 1 ]; then SKIPGRP[$2]=1; return 0; fi
    hqq tab focus "$CTRL_TAB"; render
    IFS=$'\t' read -r _x m <"$RUNDIR/state/$(sanitize "$1").done"
    case "$m" in
      *RESTART_FAILED*) printf '\n \033[1;31m%s: service restart failed\033[0m (%s)\n' "$1" "${m##*RESTART_FAILED=}" ;;
      *)                printf '\n \033[1;31m%s did not pass its health check\033[0m (%s)\n' "$1" "${m##*APP_FAILED=}" ;;
    esac
    printf ' The other hosts in "%s" are its HA partners.\n Patch them anyway? [y/N] ' "$2"
    while :; do
      read_key
      case "$KEY" in
        y|Y)           printf 'y\n'; break ;;
        ENTER|n|N|q|Q) printf 'n\n'; SKIPGRP[$2]=1; break ;;
        '?')           printf '?\n y - patch the partners anyway\n n - leave them out of this run (default)\n ? - print help\n Patch them anyway? [y/N] ' ;;
      esac
    done
    LAST_TAB=""
  }

  mark_skipped() {
    local h a
    for h in "$@"; do
      a="$(sanitize "$h")"
      [ -f "$RUNDIR/state/$a.done" ] || printf 'skipped\n' >"$RUNDIR/state/$a.phase"
    done
  }

  # ── pre-flight: the special hosts ──────────────────────────────────────────
  # Runs before anything is patched, dry run or not, so it never relies on you
  # having done a dry run first. Only fleet hosts whose tag carries a rule are
  # asked, so on an ordinary Monday this is a handful of quick ssh calls.
  PF="$RUNDIR/preflight.tsv"; : >"$PF"
  QUIT=0; SKIP_CANARY=0; HELD=()
  declare -A GATED=()

  set_phase() { printf '%s\n' "$2" >"$RUNDIR/state/$(sanitize "$1").phase"; }

  preflight() {
    [ -n "${RULES_FILE:-}" ] && [ -r "$RULES_FILE" ] || return 0
    local tag re act nt after h a rc pk why hits=0
    local -A infleet=()
    for h in "${FLEET[@]}"; do infleet[$h]=1; done
    mkdir -p "$RUNDIR/preflight"
    printf '\033[1m pre-flight\033[0m  \033[2mhosts with a rule in %s\033[0m\n\n' "$RULES_FILE"

    # Health groups first, so an unhealthy HA group wins over any package rule.
    # Every member counts, also one that is not in this run: patching one partner on
    # its own is only safe while the other is up.
    local htag hurl m bad res inrun
    while IFS=$'\037' read -r htag hurl; do
      inrun=()
      while read -r m; do [ -n "$m" ] && [ -n "${infleet[$m]:-}" ] && inrun+=("$m"); done < <(select_hosts "$htag")
      [ "${#inrun[@]}" -gt 0 ] || continue
      bad=""
      while read -r m; do
        [ -n "$m" ] || continue
        printf '   %-26s ' "$m"
        if res=$(health_probe "$m" "$hurl"); then
          printf '\033[2mhealth %s\033[0m\n' "$res"
        else
          printf '\033[1;31mhealth %s\033[0m\n' "$res"; bad="$bad $m=${res%% *}"
        fi
      done < <(select_hosts "$htag")
      [ -n "$bad" ] || continue
      for m in "${inrun[@]}"; do
        GATED[$m]=exclude
        printf '%s\t%s\t%s\t%s\t%s\n' "$m" exclude "(not healthy:$bad)" \
          "HA group $htag is not fully up, so none of it is patched now" "" >>"$PF"
        hits=$((hits+1))
      done
    done < <(health_lines)

    while IFS=$'\037' read -r tag re act nt after; do
      [ -n "$tag" ] || continue
      case "$tag" in health|restart|pre|post) continue ;; esac   # not package rules
      while read -r h; do
        [ -n "$h" ] && [ -n "${infleet[$h]:-}" ] || continue
        [ -n "${GATED[$h]:-}" ] && continue          # first rule that hits wins
        a="$(sanitize "$h")"
        # One check-update per host, however many rules point at it.
        if [ ! -f "$RUNDIR/preflight/$a.rc" ]; then
          printf '   %-26s ' "$h"
          # stderr goes to .err: it used to go to /dev/null, which turned a
          # timeout, an ssh refusal and a sudo password prompt into the same
          # bare "could not check" with nothing left to look at afterwards.
          timeout "${TIMEOUT}s" "$SSH_BIN" -o BatchMode=yes -o ConnectTimeout=10 -o ClearAllForwardings=yes "$h" \
            bash -s -- 0 report <<<"$REMOTE_PAYLOAD" 2>"$RUNDIR/preflight/$a.err" | tr -d '\r' >"$RUNDIR/preflight/$a.out"
          rc=${PIPESTATUS[0]}
          if grep -qE 'UPDATES_AVAILABLE|UP_TO_DATE' "$RUNDIR/preflight/$a.out"; then
            rc=0
          else
            [ "$rc" = 0 ] && rc=1
            # Say why, shortest useful form first. The remote markers win over
            # stderr because they are what the payload meant to tell us.
            why=$(grep -hoE 'CHECK_ERROR rc=[0-9]+|NO_PKG_MGR' "$RUNDIR/preflight/$a.out" | head -1)
            [ "$rc" = 124 ] && why="timed out after ${TIMEOUT}s${why:+, $why}"
            [ -n "$why" ] || why=$(tr -d '\r' <"$RUNDIR/preflight/$a.err" \
                                   | grep -vE '^[[:space:]]*$|^Warning: Permanently added' | tail -1)
            [ -n "$why" ] || why="ssh rc=$rc, no output"
            printf '%s\n' "$why" >"$RUNDIR/preflight/$a.why"
          fi
          printf '%s\n' "$rc" >"$RUNDIR/preflight/$a.rc"
          if [ "$rc" = 0 ]; then
            printf '\033[2m%s\033[0m\n' "$(grep -oE 'UPDATES_AVAILABLE [0-9]+|UP_TO_DATE' "$RUNDIR/preflight/$a.out" | head -1)"
          else
            printf '\033[1;31mcould not check\033[0m  \033[2m%s\033[0m\n' "$(cat "$RUNDIR/preflight/$a.why")"
          fi
        fi
        read -r rc <"$RUNDIR/preflight/$a.rc"
        if [ "$rc" = 0 ]; then
          # Package names without the arch, so a regex like ^tomcat$ means what it says.
          _hit=$(grep -E '^[^[:space:]]+\.[^[:space:]]+[[:space:]]' "$RUNDIR/preflight/$a.out" \
                 | awk '{print $1}' | sed 's/\.[^.]*$//' | grep -E -- "$re" | sort -u)
          # Show what the rule matched, not every package: one Ruby patch alone is
          # a dozen rubygem-* lines. "ruby rubygem (17 packages)" says the same.
          pk=""
          if [ -n "$_hit" ]; then
            pk="$(printf '%s\n' "$_hit" | grep -oE -- "$re" | sed 's/[-_.]$//' | sort -u | paste -sd' ' -)"
            pk="$pk ($(printf '%s\n' "$_hit" | wc -l) packages)"
          fi
        else
          # A host we cannot see into is not a host we can call safe.
          pk="(could not check: $(cat "$RUNDIR/preflight/$a.why" 2>/dev/null))"
        fi
        [ -n "$pk" ] || continue
        GATED[$h]="$act"
        printf '%s\t%s\t%s\t%s\t%s\n' "$h" "$act" "$pk" "$nt" "$after" >>"$PF"
        hits=$((hits+1))
      done < <(select_hosts "$tag")
    done < <(tr -d '\r' <"$RULES_FILE" | awk -F' [|] ' '
               /^[[:space:]]*(#|$)/ { next }
               { sub(/[ \t]+[|][ \t]*$/, "")      # an empty last field leaves a bare " |"
                 for (i=1;i<=5;i++) gsub(/^[ \t]+|[ \t]+$/, "", $i)
                 printf "%s\037%s\037%s\037%s\037%s\n", $1, $2, $3, $4, $5 }')

    if [ "$hits" -eq 0 ]; then
      printf '\n \033[32m✓ nothing special pending\033[0m\n'; sleep 1; return 0
    fi

    printf '\n \033[1mPRE-FLIGHT\033[0m  %d host(s) need attention\n\n' "$hits"
    local sym col
    while IFS=$'\t' read -r h act pk nt after; do
      case "$act" in
        pause)   sym='⏸'; col='1;33' ;;
        exclude) sym='✗'; col='1;31' ;;
        *)       sym='!'; col='1;36' ;;
      esac
      printf ' \033[%sm%s %-24s %-7s\033[0m %-34s %s\n' "$col" "$sym" "$h" "$act" "${pk:0:34}" "$nt"
    done <"$PF"
    printf '\n'

    note request run "Pre-flight" "$hits special host(s) need attention"
    if [ "$APPLY" != 1 ]; then
      # A dry run changes nothing, so yes is a safe default here (apt/dnf style).
      printf ' \033[2mDry run: nothing is changed.\033[0m  Continue? [Y/n] '
      while :; do
        read_key
        case "$KEY" in
          ENTER|y|Y) printf 'y\n'; return 0 ;;
          n|N|q|Q)   printf 'n\n'; QUIT=1; return 0 ;;
          '?')       printf '?\n y - run the dry run (default)\n n - quit\n ? - print help\n Continue? [Y/n] ' ;;
        esac
      done
    fi
    if [ "$ASSUME_YES" = 1 ]; then
      printf ' \033[2m--yes: no one to answer, paused hosts are excluded from this run.\033[0m\n'
      sleep 3; apply_gates yes; return 0
    fi
    # Short labels; the details sit behind '?' (git add -p style). No default:
    # this choice shapes a production run, so Enter does nothing.
    printf ' [c] continue\n'
    printf ' [e] exclude flagged hosts\n'
    printf ' [w] skip canary\n'
    printf ' [q] quit                  [?] help\n > '
    while :; do
      read_key
      case "$KEY" in
        c|C) printf 'c\n'; apply_gates c; return 0 ;;
        e|E) printf 'e\n'; apply_gates e; return 0 ;;
        w|W) printf 'w\n'; SKIP_CANARY=1; apply_gates c; return 0 ;;
        q|Q) printf 'q\n'; QUIT=1; return 0 ;;
        '?') printf '?\n c - continue, the rules apply (paused hosts wait until after the fleet)\n e - exclude every host listed above\n w - continue without the canary\n q - quit, nothing is patched\n > ' ;;
      esac
    done
  }

  # $1 = c (honour each rule), e (leave every flagged host out), yes (unattended)
  apply_gates() {
    local h keep=()
    for h in "${FLEET[@]}"; do
      case "${GATED[$h]:-}:$1" in
        :*)                    keep+=("$h") ;;
        *:e|exclude:*)         set_phase "$h" excluded ;;
        warn:*)                keep+=("$h") ;;
        pause:yes)             set_phase "$h" excluded ;;
        pause:*)               set_phase "$h" held; HELD+=("$h") ;;
      esac
    done
    FLEET=("${keep[@]+"${keep[@]}"}")
  }

  # After the fleet: each held host gets its moment, one at a time.
  run_held() {
    local h line _x act pk nt after k _ht _hu
    for h in "${HELD[@]}"; do
      [ "$STOP" = 1 ] && break
      IFS=$'\037' read -r _ht _hu <<<"$(health_for "$h")"
      if [ -n "$_ht" ] && [ -n "${SKIPGRP[$_ht]:-}" ]; then
        printf '\n \033[2m%s skipped: a partner in "%s" failed its health check\033[0m\n' "$h" "$_ht"
        set_phase "$h" excluded; continue
      fi
      line=$(awk -F'\t' -v h="$h" '$1 == h' "$PF" | head -1)
      IFS=$'\t' read -r _x act pk nt after <<<"$line"
      hqq tab focus "$CTRL_TAB"; render
      note request run "Paused: $h" "$nt"
      printf '\n \033[1;33m⏸ %s\033[0m  %s\n   %s\n\n Patch %s now? [y/N/q] ' "$h" "$pk" "$nt" "$h"
      while :; do
        read_key
        case "$KEY" in
          y|Y)       printf 'y\n'; LAST_TAB=""; run_phase fleet "$h"; flagged=$(( ${flagged:-0} + $? )); break ;;
          ENTER|n|N) printf 'n\n'; break ;;
          # q as in git add -p: not this one, and none of the rest either.
          q|Q)       printf 'q\n'; return 0 ;;
          '?')       printf '?\n y - patch it now\n n - skip this host (default)\n q - skip it and all remaining paused hosts\n ? - print help\n Patch %s now? [y/N/q] ' "$h" ;;
        esac
      done
    done
  }

  # ── the run ──
  clear
  preflight
  render
  if [ "$QUIT" = 1 ]; then
    mark_skipped "${CANARY[@]+"${CANARY[@]}"}" "${FLEET[@]}"
    note done run "Patch run cancelled" "quit at pre-flight, nothing patched"
  elif [ "$APPLY" != 1 ]; then
    run_phase check "${ALL[@]}"; flagged=$?
    note done run "Patch dry-run finished" "${#ALL[@]} hosts checked, $flagged failed"
  else
    cfail=0
    if [ "$SKIP_CANARY" = 1 ]; then
      mark_skipped "${CANARY[@]+"${CANARY[@]}"}"
    elif [ "${#CANARY[@]}" -gt 0 ]; then
      run_phase canary "${CANARY[@]}"; cfail=$?
    fi
    go=0
    if [ "$STOP" = 1 ]; then go=0
    elif [ "$SKIP_CANARY" = 1 ]; then go=1
    elif [ "$ASSUME_YES" = 1 ]; then
      if [ "$cfail" -gt 0 ]; then
        note request run "Canary FAILED" "$cfail canary host(s) failed — remaining hosts untouched"
      else
        go=1
      fi
    else
      hqq tab focus "$CTRL_TAB"; render
      if [ "$cfail" -gt 0 ]; then
        note request run "Canary FAILED" "$cfail canary host(s) failed — waiting for you"
      else
        note done run "Canary done" "Waiting for your go-ahead on ${#FLEET[@]} remaining hosts"
      fi
      printf '\n'
      _warn=0
      for _c in "${CANARY[@]+"${CANARY[@]}"}"; do
        _ca="$(sanitize "$_c")"
        [ -f "$RUNDIR/state/$_ca.done" ] || continue
        IFS=$'\t' read -r _crc _cm <"$RUNDIR/state/$_ca.done"
        if [ "$(classify_sym "$_cm")" != "OK " ]; then
          printf ' \033[1;31m✗\033[0m %-24s %s\n' "$_c" "$_cm"
        else
          case "$_cm" in
            *UNHEALTHY*|*HEALTH_UNKNOWN*|*REBOOT_UNVERIFIED*)
              _warn=1; printf ' \033[1;33m!\033[0m %-24s %s\n' "$_c" "$_cm" ;;
            *) printf ' \033[32m✓\033[0m %-24s %s\n' "$_c" "$_cm" ;;
          esac
        fi
      done
      _more=""; [ "${#HELD[@]}" -gt 0 ] && _more=" (+${#HELD[@]} paused for later)"
      # Both are the same [y/N] question, default no. A failed canary used to
      # skip the fleet outright, which meant relaunching with --no-canary whenever
      # it failed for a reason unrelated to the patches (an unreachable test box).
      # Wording after apt's "Continue anyway? [y/N]" when errors are pending.
      if [ "$cfail" -gt 0 ]; then
        printf '\n \033[1;31mCanary failed on %d host(s).\033[0m\n Patch the %d remaining hosts anyway?%s [y/N] ' \
               "$cfail" "${#FLEET[@]}" "$_more"
      elif [ "${#CANARY[@]}" -eq 0 ]; then
        printf '\n No canary in this run. Patch the %d hosts?%s [y/N] ' "${#FLEET[@]}" "$_more"
      elif [ "$_warn" = 1 ]; then
        printf '\n \033[1;33mCanary passed with warnings.\033[0m Patch the %d remaining hosts?%s [y/N] ' "${#FLEET[@]}" "$_more"
      else
        printf '\n \033[1;32mCanary healthy.\033[0m Patch the %d remaining hosts?%s [y/N] ' "${#FLEET[@]}" "$_more"
      fi
      while :; do
        read_key
        case "$KEY" in
          y|Y)             printf 'y\n'; go=1; break ;;
          ENTER|n|N|q|Q)   printf 'n\n'; break ;;
          '?')             printf '?\n y - patch them\n n - stop here, nothing more is patched (default)\n ? - print help\n [y/N] ' ;;
        esac
      done
      # You are on the fleet tab because we pulled you here to ask. That is not
      # "wandering off", so do not let it count as such — clear the follow
      # anchor and the first fleet host takes you straight back to the action.
      LAST_TAB=""
    fi
    if [ "$go" = 1 ]; then
      flagged=0
      if [ "${#FLEET[@]}" -gt 0 ]; then run_phase fleet "${FLEET[@]}"; flagged=$?; fi
      run_held
      if [ "$STOP" = 1 ]; then
        note request run "Patch run stopped" "stopped on your key · $flagged failed so far"
      else
        note done run "Fleet patching finished" "${#FLEET[@]} hosts, $flagged failed"
      fi
    else
      mark_skipped "${FLEET[@]+"${FLEET[@]}"}"
    fi
  fi

  # ── the report ──
  write_report() {
    local out="$RUNDIR/report.txt" h a rc m n ok bad skipped
    n=${#ALL[@]}; ok=0; bad=0; skipped=0
    for h in "${ALL[@]}"; do
      case "$(host_state "$(sanitize "$h")")" in
        ok) ok=$((ok+1)) ;; failed) bad=$((bad+1)) ;; skipped|pending) skipped=$((skipped+1)) ;;
      esac
    done
    {
      printf 'patch-herdr · %s · %s\n' "$TAG" "$MODE_TXT"
      printf 'finished %s\n' "$(date '+%Y-%m-%d %H:%M:%S')"
      printf 'run      %s\n\n' "$RUNDIR"
      printf '%d host(s): %d ok, %d failed, %d not reached\n' "$n" "$ok" "$bad" "$skipped"
      [ "${STOP:-0}" = 1 ] && printf 'stopped on your key; the host in flight finished, the rest never started\n'
      [ "${QUIT:-0}" = 1 ] && printf 'quit at the pre-flight; nothing was patched\n'
      [ "${SKIP_CANARY:-0}" = 1 ] && printf 'canary skipped at the pre-flight prompt\n'

      if [ -s "$RUNDIR/preflight.tsv" ]; then
        printf '\nSPECIAL HOSTS — rules: %s\n' "$RULES_FILE"
        local act pk nt after res ph
        while IFS=$'\t' read -r h act pk nt after; do
          a="$(sanitize "$h")"
          if [ -f "$RUNDIR/state/$a.done" ]; then
            [ "$(host_state "$a")" = ok ] && res=patched || res=failed
            [ "$APPLY" = 1 ] || res=checked
          else
            ph=$(cat "$RUNDIR/state/$a.phase" 2>/dev/null)
            case "$ph" in
              excluded) res="excluded" ;;
              held)     res="paused, not patched" ;;
              *)        res="not reached" ;;
            esac
          fi
          printf '  %-26s %-8s %-18s %s\n' "$h" "$act" "$res" "$pk"
          printf '  %-26s %s\n' '' "$nt"
          [ -n "$after" ] && [ "$res" = patched ] && printf '  %-26s afterwards: %s\n' '' "$after"
        done <"$RUNDIR/preflight.tsv"
      fi

      if [ "$bad" -gt 0 ]; then
        printf '\nFAILED — these need a look\n'
        for h in "${ALL[@]}"; do
          a="$(sanitize "$h")"
          [ "$(host_state "$a")" = failed ] || continue
          IFS=$'\t' read -r rc m <"$RUNDIR/state/$a.done"
          printf '  %-26s %-34s %s\n' "$h" "$m" "$RUNDIR/logs/${h//\//_}.log"
        done
      fi

      if [ "$skipped" -gt 0 ]; then
        printf '\nNOT REACHED\n'
        for h in "${ALL[@]}"; do
          case "$(host_state "$(sanitize "$h")")" in skipped|pending) printf '  %s\n' "$h" ;; esac
        done
      fi

      if [ "$ok" -gt 0 ]; then
        printf '\nOK\n'
        for h in "${ALL[@]}"; do
          a="$(sanitize "$h")"
          [ "$(host_state "$a")" = ok ] || continue
          IFS=$'\t' read -r rc m <"$RUNDIR/state/$a.done"
          printf '  %-26s %s\n' "$h" "$m"
        done
      fi

      printf '\nNothing here closes on its own. Every host keeps its tab and its\n'
      printf 'scrollback until you end the session (q).\n'
      printf '\nsummary.tsv  %s\n' "$RUNDIR/summary.tsv"
      printf 'logs         %s/logs/\n' "$RUNDIR"
      printf 'read again   patch-herdr.sh --report\n'
      printf 'detach       ctrl+b d   (come back with: patch-herdr.sh --attach)\n'
      printf 'tear down    patch-herdr.sh --session %s --stop\n' "$SESSION"
    } >"$out"
    ln -sfn "$RUNDIR" "$HOME/patch-logs/latest-herdr"
    printf '%s\n' "$out"
  }

  REPORT="$(write_report)"
  hqq tab focus "$CTRL_TAB"

  # The run is over, which is exactly when you are staring at 53 tabs and want
  # the clean ones gone. This used to exit here, so the keys died with it and
  # the tab became an ordinary shell.
  clean_left() {
    local i n=0
    for (( i=0; i<${#ALL[@]}; i++ )); do
      [ -n "${TABOF[${SAN[$i]}]:-}" ] || continue
      set_state "$i"; [ "$ST" = ok ] && n=$((n+1))
    done
    printf '%s' "$n"
  }
  show_report() { clear; cat "$REPORT"; }
  show_report
  while :; do
    _left=$(clean_left)
    if [ "$_left" -gt 0 ]; then
      printf '\n\033[2m[x] close the %s clean tabs   [q] quit and close all tabs   [?] help\033[0m ' "$_left"
    else
      printf '\n\033[2m[q] quit and close all tabs   [?] help\033[0m '
    fi
    read_key
    [ "$KEY_EOF" = 1 ] && { printf '\n'; break; }
    case "$KEY" in
      x|X)   close_healthy; show_report ;;
      '?')   printf '\n   x close the ✓ tabs (logs stay on disk) · q or Esc end the session, asks first\n' ;;
      q|Q)
        # Confirmed, because this throws away every pane and its scrollback.
        # The logs and the report are on disk and survive; what you lose is the
        # ability to scroll back through a host without opening its log file.
        printf '\n \033[1;33mClose all tabs and end this session? [y/N]\033[0m '
        read_key; printf '\n'
        case "$KEY" in
          y|Y)
            printf '\n Stopping. Everything is still in %s\n' "$RUNDIR"
            printf ' Read it again later with:  patch-herdr.sh --report\n\n'
            rm -f "$HOME/patch-logs/.$SESSION.lock"
            # Hand the teardown to a detached process. Stopping the server kills
            # this pane and this script with it, so anything run inline after the
            # stop never happens — which is how the session was left behind as
            # 'stopped' instead of removed.
            setsid --fork bash -c "herdr session stop $(printf '%q' "$SESSION") >/dev/null 2>&1
                                   sleep 2
                                   herdr session delete $(printf '%q' "$SESSION") >/dev/null 2>&1" \
                   </dev/null >/dev/null 2>&1
            sleep 5
            exit 0 ;;
          *) show_report ;;
        esac
        ;;
    esac
  done
  exit 0
fi

# ══════════════════════════════════════════════════════════════════════════════
# MAIN
# ══════════════════════════════════════════════════════════════════════════════
while [ "$#" -gt 0 ]; do
  case "$1" in
    --apply)       APPLY=1 ;;
    --dry|--dry-run) APPLY=0 ;;
    --reboot)      REBOOT="$2"; shift ;;
    --no-canary)   DO_CANARY=0 ;;
    --tag)         TAG="$2"; shift ;;
    --canary-tag)  CANARY_TAG="$2"; shift ;;
    --session)     SESSION="$2"; shift ;;
    --no-follow)   FOLLOW=0 ;;
    --shell)       SHELL_MODE="$2"; shift ;;
    --sound)       SOUND_MODE="$2"; shift ;;
    --yes|-y)      ASSUME_YES=1 ;;
    --timeout)     TIMEOUT="$2"; shift ;;
    --upgrade-timeout) UPGRADE_TIMEOUT="$2"; shift ;;
    --reboot-wait) REBOOT_WAIT="$2"; shift ;;
    --no-attach)   ATTACH=0 ;;
    --resume)         RESUME=resume ;;
    --retry-failed|--retry-flagged)  RESUME=flagged ;;
    --retry-pending)  RESUME=pending ;;
    --from)           RESUME_DIR="$2"; shift ;;
    --canary-check)   CANARY_CHECK="$2"; shift ;;
    --force)          FORCE=1 ;;
    --attach)      MODE="attach" ;;
    --report)      MODE="report" ;;
    --stop)        MODE="stop" ;;
    --rules)       RULES_FILE="$2"; shift ;;
    --no-rules)    RULES_FILE="" ;;
    -h|--help)     sed -n '2,/^set -uo pipefail/{/^set -uo/d;p}' "$0"; exit 0 ;;
    -*)            echo "Unknown option: $1" >&2; exit 2 ;;
    *)             EXPLICIT+=("$1") ;;
  esac
  shift
done

[ "$SESSION" = "default" ] && { echo "Refusing to use the default Herdr session." >&2; exit 1; }

case "$MODE" in
  attach) exec herdr session attach "$SESSION" ;;
  report) rep="${EXPLICIT[0]:-$HOME/patch-logs/latest-herdr/report.txt}"
          [ -d "$rep" ] && rep="$rep/report.txt"
          [ -r "$rep" ] || { echo "No report at $rep" >&2; exit 1; }
          cat "$rep"; exit 0 ;;
  stop)   # Run from inside the instance's own pane — which is the common case,
          # since that is where you are when you decide you are done — stopping
          # the server kills this process mid-line and the delete never happens,
          # leaving the session listed as 'stopped' forever. Hand it to a
          # detached process that outlives the server.
          rm -f "$HOME/patch-logs/.$SESSION.lock"
          setsid --fork bash -c "herdr session stop $(printf '%q' "$SESSION") >/dev/null 2>&1
                                 sleep 2
                                 herdr session delete $(printf '%q' "$SESSION") >/dev/null 2>&1" \
                 </dev/null >/dev/null 2>&1
          echo "Herdr instance '$SESSION' stopped and removed."
          sleep 4; exit 0 ;;
esac

# Herdr blocks nested launches by design, so this cannot attach from inside a pane.
if [ "${HERDR_ENV:-}" = "1" ] && [ "$ATTACH" = 1 ]; then
  cat >&2 <<EOF
You are inside a Herdr pane. Herdr blocks nested launches, so this script
cannot attach you to the patch instance from here.

Run it from a plain terminal. Or build it headless from here and attach there:

    $(basename "$0") <your options> --no-attach
    herdr session attach $SESSION
EOF
  exit 1
fi

[ -r "$CFG" ] || { echo "Cannot read SSH config: $CFG" >&2; exit 1; }

# A rules file with a typo in it must stop the run here, before anything is
# patched — not quietly let the one host it was written for through.
if [ -n "$RULES_FILE" ] && [ -r "$RULES_FILE" ]; then
  _bad=$(tr -d '\r' <"$RULES_FILE" | awk -F' [|] ' '
    /^[[:space:]]*(#|$)/ { next }
    { sub(/[ \t]+[|][ \t]*$/, ""); f=$1; gsub(/^[ \t]+|[ \t]+$/, "", f)
      a=$3; gsub(/^[ \t]+|[ \t]+$/, "", a)
      if (f == "health") { if (NF < 3 || a !~ /^https?:\/\//) printf "  line %d: %s\n", NR, $0; next }
      if (f == "pre" || f == "post") { if (NF < 4) printf "  line %d: %s\n", NR, $0; next }
      if (f == "restart") { s=$4; gsub(/^[ \t]+|[ \t]+$/, "", s)
                            if (NF < 4 || s !~ /^[A-Za-z0-9@._-]+$/) printf "  line %d: %s\n", NR, $0; next }
      if (NF < 3 || (a != "warn" && a != "pause" && a != "exclude")) printf "  line %d: %s\n", NR, $0 }')
  if [ -n "$_bad" ]; then
    echo "Rules file $RULES_FILE has lines I cannot read (need: tag | regex | warn|pause|exclude | note, health | tag | https://..., restart | tag | regex | service, or pre|post | tag | regex | command):" >&2
    printf '%s\n' "$_bad" >&2
    exit 1
  fi
fi

if [ -n "$RESUME" ]; then
  # Everything needed to carry on from a previous run is already in its directory:
  # who was meant to be patched, who finished, and how it went. Re-running used to
  # mean retyping hostnames.
  SRC="${RESUME_DIR:-$HOME/patch-logs/latest-herdr}"
  [ -d "$SRC" ] || { echo "No run directory at $SRC" >&2; exit 1; }
  [ -r "$SRC/run.env" ] || { echo "$SRC has no run.env — not a patch-herdr run" >&2; exit 1; }
  # Carry the original intent. Resuming a dry run must not silently start applying.
  APPLY=$(sed -n 's/^APPLY=//p'  "$SRC/run.env" | head -1)
  REBOOT=$(sed -n "s/^REBOOT=//p" "$SRC/run.env" | head -1 | tr -d "'\"")
  TAG=$(sed -n "s/^TAG=//p"      "$SRC/run.env" | head -1 | tr -d "'\"")
  pick() {  # $1 = host list file; prints the hosts this mode should re-run
    local h a _rc _m st
    [ -r "$1" ] || return 0
    while read -r h; do
      [ -n "$h" ] || continue
      a="$(sanitize "$h")"
      if [ -f "$SRC/state/$a.done" ]; then
        IFS=$'\t' read -r _rc _m <"$SRC/state/$a.done"
        [ "$(classify_sym "$_m")" = "OK " ] && st=ok || st=failed
      else
        st=pending
      fi
      case "$RESUME:$st" in
        resume:failed|resume:pending|flagged:failed|pending:pending) printf '%s\n' "$h" ;;
      esac
    done <"$1"
  }
  mapfile -t CANARY < <(pick "$SRC/hosts-canary")
  mapfile -t FLEET  < <(pick "$SRC/hosts-fleet")
  if [ "${#CANARY[@]}" -eq 0 ]; then DO_CANARY=0; fi
  if [ "${#FLEET[@]}" -eq 0 ] && [ "${#CANARY[@]}" -eq 0 ]; then
    echo "Nothing to do: every host in $SRC finished cleanly." >&2; exit 0
  fi
  echo "Resuming from $SRC ($RESUME)"
elif [ "${#EXPLICIT[@]}" -gt 0 ]; then
  # Catch a stale or mistyped alias here rather than burning a whole run on it.
  # ssh silently falls back to resolving the literal string when no Host block
  # matches, so the failure you get is an unhelpful "could not resolve".
  mapfile -t KNOWN < <(grep -E '^[[:space:]]*Host[[:space:]]' "$CFG" | tr -d '\r' | awk '{print $2}')
  miss=()
  for h in "${EXPLICIT[@]}"; do
    found=0
    for k in "${KNOWN[@]}"; do [ "$k" = "$h" ] && { found=1; break; }; done
    # A name with a dot is presumably a real FQDN, not a config alias — allow it.
    [ "$found" = 0 ] && case "$h" in *.*) found=1 ;; esac
    [ "$found" = 0 ] && miss+=("$h")
  done
  if [ "${#miss[@]}" -gt 0 ]; then
    for h in "${miss[@]}"; do
      printf 'Not in %s: %s\n' "$CFG" "$h" >&2
      sug=$(printf '%s\n' "${KNOWN[@]}" | grep -iF -- "$h" | head -3 | paste -sd' ' -)
      [ -n "$sug" ] && printf '  did you mean: %s\n' "$sug" >&2
    done
    exit 1
  fi
  FLEET=("${EXPLICIT[@]}"); CANARY=(); DO_CANARY=0
else
  mapfile -t FLEET  < <(select_hosts "$TAG")
  mapfile -t CANARY < <(select_hosts "$CANARY_TAG")
fi
[ "${#FLEET[@]}" -gt 0 ] || { echo "No hosts tagged '$TAG' in $CFG" >&2; exit 1; }
[ "$DO_CANARY" = 1 ] || CANARY=()

# One run at a time. Two control loops in the same instance would both open tabs
# and both patch the same hosts, and nothing used to stop that.
LOCK="$HOME/patch-logs/.$SESSION.lock"
if [ -f "$LOCK" ] && [ "$FORCE" != 1 ]; then
  read -r _ldir <"$LOCK" 2>/dev/null || _ldir=""
  if [ -n "$_ldir" ] && [ -d "$_ldir" ] && [ ! -f "$_ldir/report.txt" ] \
     && herdr --session "$SESSION" tab list >/dev/null 2>&1; then
    echo "A run started in $_ldir has no report yet and the '$SESSION' instance is up." >&2
    echo "Attach with: patch-herdr.sh --attach    (or --force to start anyway)" >&2
    exit 1
  fi
  if [ -n "$_ldir" ] && [ ! -f "$_ldir/report.txt" ]; then
    echo "Note: $_ldir stopped without finishing — some hosts may be in an unknown state." >&2
    echo "      patch-herdr.sh --resume --from $_ldir   picks up where it left off." >&2
  fi
fi

SELF="$(readlink -f "$0")"
# A patch run wants a different sidebar from your day-to-day session: flagged
# hosts sorted to the top, one line per host, the run counters on the workspace
# row. Pointing only this instance at its own config keeps all of that out of
# your daily one. Note a separate config starts from herdr's defaults, so
# patch.toml has to restate anything of yours that matters.
PATCH_CFG="${HERDR_PATCH_CONFIG:-$(dirname "$SELF")/../herdr/.config/herdr/patch.toml}"
[ -r "$PATCH_CFG" ] && export HERDR_CONFIG_PATH="$PATCH_CFG"
RUNDIR="$HOME/patch-logs/$(date +%Y%m%d-%H%M%S)-$TAG-herdr"
mkdir -p "$RUNDIR/logs" "$RUNDIR/state"
printf '#rc\thost\tmarker\tts\tmode\tphase\telapsed_s\tpending\n' >"$RUNDIR/summary.tsv"
: >"$RUNDIR/hosts-canary"
[ "${#CANARY[@]}" -gt 0 ] && printf '%s\n' "${CANARY[@]}" >"$RUNDIR/hosts-canary"
printf '%s\n' "${FLEET[@]}" >"$RUNDIR/hosts-fleet"
printf '%s\n' "$RUNDIR" >"$LOCK"

cat >"$RUNDIR/run.env" <<EOF
SESSION=$(printf '%q' "$SESSION")
APPLY=$APPLY
REBOOT=$(printf '%q' "$REBOOT")
TAG=$(printf '%q' "$TAG")
TIMEOUT=$TIMEOUT
UPGRADE_TIMEOUT=${UPGRADE_TIMEOUT:-3600}
REBOOT_WAIT=$REBOOT_WAIT
ASSUME_YES=$ASSUME_YES
FOLLOW=$FOLLOW
SHELL_MODE=$(printf '%q' "$SHELL_MODE")
CANARY_CHECK=$(printf '%q' "$CANARY_CHECK")
SOUND_MODE=$(printf '%q' "$SOUND_MODE")
SSH_BIN=$(printf '%q' "$SSH_BIN")
CFG=$(printf '%q' "$CFG")
RULES_FILE=$(printf '%q' "$RULES_FILE")
SELF=$(printf '%q' "$SELF")
RUNDIR=$(printf '%q' "$RUNDIR")
EOF

echo "Mode: $([ "$APPLY" = 1 ] && echo "APPLY (fleet reboot=$REBOOT)" || echo "DRY-RUN")  |  one host at a time, a tab each"
[ "${#CANARY[@]}" -gt 0 ] && echo "Canary (${#CANARY[@]}): ${CANARY[*]}"
echo "Fleet  (${#FLEET[@]})"
echo "Logs:  $RUNDIR"

server_start || exit 1

# --focus, not --no-focus: herdr 0.9.1 creates an empty workspace of its own at
# server start, and attaching before the first host tab opens would otherwise drop
# you into that empty one rather than the patch run.
created=$(hq workspace create --label "patch $TAG $(date +%H:%M)" --focus)
WS=$(printf   '%s' "$created" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["workspace"]["workspace_id"])' 2>/dev/null)
CTRL=$(printf '%s' "$created" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["root_pane"]["pane_id"])' 2>/dev/null)
CTAB=$(printf '%s' "$created" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["tab"]["tab_id"])' 2>/dev/null)
[ -n "$WS" ] && [ -n "$CTRL" ] || { echo "Could not create the patch workspace." >&2; exit 1; }

hqq tab rename "$CTAB" "fleet"
hqq pane rename "$CTRL" "fleet"
{ echo "WS=$WS"; echo "CTRL_TAB=$(printf '%q' "$CTAB")"; } >>"$RUNDIR/run.env"

for i in $(seq 1 20); do hq pane get "$CTRL" | grep -q '"pane_id"' && break; sleep 0.25; done
# The control pane is the workspace's own root shell, so when the run ends it
# drops back to a prompt instead of being destroyed.
hqq pane run "$CTRL" "$(printf '%q' "$SELF") --control $(printf '%q' "$RUNDIR")"

if [ "$ATTACH" = 1 ]; then
  echo; echo "Attaching. Detach with ctrl+b d — the run keeps going."
  sleep 1
  exec herdr session attach "$SESSION"
fi
echo; echo "Built headless. Attach with:  herdr session attach $SESSION"

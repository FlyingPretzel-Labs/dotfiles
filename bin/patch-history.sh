#!/usr/bin/env bash
# patch-history.sh — read the fleet's patch runs as a series, not one at a time.
#
# patch-herdr.sh and patch-monday.sh each leave a run directory under
# ~/patch-logs/. Each one answers "how did Monday go?". None of them can answer
# "who has been unreachable three Mondays running?", because that needs the runs
# side by side. This script lays them side by side. It only reads; it never
# touches a log, never opens an ssh connection and is safe to run any time.
#
# Where the data comes from, because three generations of it are on disk:
#   summary.tsv           herdr v1: rc, host, marker (no header)
#                         herdr v2: header line '#rc', then rc host marker ts
#                         mode phase elapsed_s pending
#   summary-canary.tsv    what patch-monday.sh wrote: v1 columns, one file per
#   summary-fleet.tsv     phase. The phase comes from the file name.
#   (nothing)             a few early runs left only per-host logs. They carry
#                         no result we can trust, so they are skipped and counted.
#
# Fields a row does not carry are shown as '-'. Nothing is guessed, with two
# exceptions that are read straight off the marker: 'UPDATES_AVAILABLE 47' is a
# pending count of 47, and 'UP_TO_DATE' is a pending count of 0. Older runs
# also show a duration with a leading '~': they have no end timestamp, so it is
# start-of-run to the last write of the summary file, which is a decent but not
# exact figure.
#
# Usage:
#   patch-history.sh runs                 # one line per run
#   patch-history.sh host <NAME>          # one host across every run, oldest first
#   patch-history.sh flagged [N]          # hosts flagged in the last N runs (default 5)
#   patch-history.sh pending [N]          # pending counts per host over the last N dry runs (default 6)
#   patch-history.sh stale [N]            # hosts with no OK in the last N runs (default 5)
#
# Options:
#   --demo           also count rehearsal runs (tag 'demotag'); excluded by default
#   --min-hosts N    flagged, pending and stale ignore runs with fewer than N hosts
#                    (default 10). A one-host smoke test or a canary-only run is
#                    not a patch Monday, and counting it would make every other
#                    host look like it had been missed. runs and host show everything.
#   --logs DIR       where the run directories are (default ~/patch-logs)
set -uo pipefail

# ── defaults ──────────────────────────────────────────────────────────────────
LOGS="${PATCH_LOGS:-$HOME/patch-logs}"
INCLUDE_DEMO=0; MIN_HOSTS=10
CMD=""; ARGS=()

# Colour only when a person is looking, so that piping into grep or a ticket
# stays free of escape codes.
if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  RED=$'\033[1;31m'; GRN=$'\033[32m'; YEL=$'\033[1;33m'; DIM=$'\033[2m'; BLD=$'\033[1m'; RST=$'\033[0m'
else
  RED=""; GRN=""; YEL=""; DIM=""; BLD=""; RST=""
fi

usage() { sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'; }

# ── arguments ─────────────────────────────────────────────────────────────────
while [ "$#" -gt 0 ]; do
  case "$1" in
    --demo)       INCLUDE_DEMO=1 ;;
    --min-hosts)  MIN_HOSTS="${2:-}"; shift ;;
    --logs)       LOGS="${2:-}"; shift ;;
    -h|--help)    usage; exit 0 ;;
    -*)           echo "Unknown option: $1" >&2; exit 2 ;;
    *)            if [ -z "$CMD" ]; then CMD="$1"; else ARGS+=("$1"); fi ;;
  esac
  shift
done

case "$MIN_HOSTS" in ''|*[!0-9]*) echo "--min-hosts wants a number" >&2; exit 2 ;; esac
[ -d "$LOGS" ] || { echo "No log directory: $LOGS" >&2; exit 1; }
[ -n "$CMD" ] || { usage >&2; exit 2; }

# Validate before doing any work, so a typo fails instantly.
N=""
case "$CMD" in
  runs)    ;;
  host)    [ -n "${ARGS[0]:-}" ] || { echo "host wants a name: patch-history.sh host <NAME>" >&2; exit 2; } ;;
  flagged) N="${ARGS[0]:-5}" ;;
  pending) N="${ARGS[0]:-6}" ;;
  stale)   N="${ARGS[0]:-5}" ;;
  *)       echo "Unknown command: $CMD" >&2; usage >&2; exit 2 ;;
esac
case "$N" in *[!0-9]*|0) echo "N must be a positive number" >&2; exit 2 ;; esac

# ── load every run into two flat files ────────────────────────────────────────
# Three formats on disk would otherwise mean three code paths in every command.
# So they are normalised once, here, into one row shape, and everything below
# only ever sees that:
#   rows:  run date time tag mode phase host rc marker ts elapsed pending flagged
#   meta:  run duration_seconds approximate(0|1)
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
: >"$T/rows"; : >"$T/meta"
NOSUM=0; EMPTY=0

for d in "$LOGS"/[0-9]*/; do
  [ -d "$d" ] || continue
  d="${d%/}"; base="${d##*/}"
  date_s="${base:0:8}"; time_s="${base:9:6}"
  tag="${base:16}"; tag="${tag%-herdr}"
  if [ "$tag" = demotag ] && [ "$INCLUDE_DEMO" = 0 ]; then continue; fi

  files=()
  if   [ -f "$d/summary.tsv" ]; then files=("$d/summary.tsv")
  else
    for f in "$d/summary-canary.tsv" "$d/summary-fleet.tsv"; do [ -f "$f" ] && files+=("$f"); done
  fi
  if [ "${#files[@]}" -eq 0 ]; then NOSUM=$((NOSUM+1)); continue; fi

  before=$(wc -l <"$T/rows")
  for f in "${files[@]}"; do
    # The phase for a patch-monday run only exists in the file name.
    case "${f##*/}" in
      summary-canary.tsv) fphase=canary ;;
      summary-fleet.tsv)  fphase=fleet ;;
      *)                  fphase=- ;;
    esac
    awk -F'\t' -v OFS='\t' -v run="$base" -v dt="$date_s" -v tm="$time_s" -v tag="$tag" -v fphase="$fphase" '
      { sub(/\r$/, "") }
      /^#/ || NF < 3 { next }
      {
        # The extra columns exist only in v2. For v1 they stay unknown.
        ts = ($4 != "" && NF >= 4) ? $4 : "-"
        mode = (NF >= 5 && $5 != "") ? $5 : "-"
        phase = (NF >= 6 && $6 != "") ? $6 : fphase
        el = (NF >= 7 && $7 != "") ? $7 : "-"
        pend = (NF >= 8 && $8 != "") ? $8 : "-"
        m = $3
        # The two pending facts a marker states outright.
        if (pend == "-" && match(m, /UPDATES_AVAILABLE [0-9]+/)) pend = substr(m, RSTART + 18, RLENGTH - 18)
        if (pend == "-" && m == "UP_TO_DATE") pend = 0
        # Same failure tokens as patch-herdr.sh classify_sym, so "flagged" here
        # always agrees with the report that run printed.
        fl = (m ~ /UPGRADE_FAILED|CHECK_ERROR|NO_PKG_MGR|TIMEOUT|UNREACHABLE|NO_RETURN|HOSTKEY/ || m == "NO_OUTPUT") ? 1 : 0
        print run, dt, tm, tag, mode, phase, $2, $1, m, ts, el, pend, fl
      }' "$f" >>"$T/rows"
  done
  after=$(wc -l <"$T/rows")
  if [ "$after" -eq "$before" ]; then EMPTY=$((EMPTY+1)); continue; fi

  # Duration. A v2 run knows when its last host finished; an older one only
  # knows when its summary was last written.
  start=$(date -d "${date_s:0:4}-${date_s:4:2}-${date_s:6:2} ${time_s:0:2}:${time_s:2:2}:${time_s:4:2}" +%s 2>/dev/null || echo 0)
  lastts=$(awk -F'\t' -v r="$base" '$1==r && $10!="-" {t=$10} END{print t}' "$T/rows")
  if [ -n "$lastts" ] && end=$(date -d "$lastts" +%s 2>/dev/null); then approx=0
  else
    end=0
    for f in "${files[@]}"; do m=$(stat -c %Y "$f" 2>/dev/null || echo 0); [ "$m" -gt "$end" ] && end="$m"; done
    approx=1
  fi
  dur=$((end - start)); [ "$start" -eq 0 ] || [ "$dur" -lt 0 ] && dur=-1
  printf '%s\t%s\t%s\n' "$base" "$dur" "$approx" >>"$T/meta"
done

# A host listed twice in one run (a canary that also sits in the fleet list)
# would be counted twice. Keep the later row, which is the final word.
awk -F'\t' -v OFS='\t' '{ k=$1 SUBSEP $7; if (!(k in last)) order[++n]=k; last[k]=$0 } END { for (i=1;i<=n;i++) print last[order[i]] }' \
  "$T/rows" >"$T/rows.d" && mv "$T/rows.d" "$T/rows"

if [ ! -s "$T/rows" ]; then
  echo "No usable summaries under $LOGS" >&2; exit 1
fi

# Runs big enough to count as a patch Monday, oldest first. Run names start with
# their timestamp, so sorting the names sorts the runs.
awk -F'\t' -v min="$MIN_HOSTS" '{ c[$1]++ } END { for (r in c) if (c[r] >= min) print r }' "$T/rows" | sort >"$T/big"
if [ "$CMD" != runs ] && [ "$CMD" != host ] && [ ! -s "$T/big" ]; then
  echo "No run has $MIN_HOSTS or more hosts. Lower --min-hosts to look at smaller runs." >&2; exit 1
fi

# What got left out, said once on stderr so a table piped elsewhere stays clean.
note_skips() {
  [ "$NOSUM" -gt 0 ] && echo "${DIM}note: $NOSUM run dir(s) have no summary file and are not shown${RST}" >&2
  [ "$EMPTY" -gt 0 ] && echo "${DIM}note: $EMPTY run dir(s) have an empty summary and are not shown${RST}" >&2
  return 0
}

# ── runs ──────────────────────────────────────────────────────────────────────
cmd_runs() {
  awk -F'\t' -v dim="$DIM" -v bld="$BLD" -v red="$RED" -v rst="$RST" '
    function fmt(s,   h, m) {
      if (s < 0) return "-"
      h = int(s / 3600); m = int((s % 3600) / 60)
      if (h > 0) return sprintf("%dh%02dm", h, m)
      if (s >= 60) return sprintf("%dm%02ds", m, s % 60)
      return s "s"
    }
    FILENAME == ARGV[1] { dur[$1] = $2; apx[$1] = $3; next }
    {
      if (!($1 in n)) { order[++r] = $1; date[$1] = $2; time[$1] = $3; tag[$1] = $4 }
      n[$1]++; if ($13) bad[$1]++; else ok[$1]++
      if ($5 != "-" && index(modes[$1], $5) == 0) modes[$1] = modes[$1] (modes[$1] == "" ? "" : "+") $5
    }
    END {
      printf "%s%-16s  %-9s %-8s %5s %4s %7s  %s%s\n", bld, "STARTED", "MODE", "TAG", "HOSTS", "OK", "FLAGGED", "DURATION", rst
      for (i = 1; i <= r; i++) {
        k = order[i]
        d = substr(date[k],1,4) "-" substr(date[k],5,2) "-" substr(date[k],7,2)
        t = substr(time[k],1,2) ":" substr(time[k],3,2)
        mo = (modes[k] == "") ? "-" : modes[k]
        du = fmt(dur[k] + 0); if (!(k in dur)) du = "-"
        if (du != "-" && apx[k] == 1) du = "~" du
        f = bad[k] + 0
        printf "%s %s  %-9s %-8s %5d %4d ", d, t, mo, tag[k], n[k], ok[k] + 0
        if (f > 0) printf "%s%7d%s", red, f, rst; else printf "%s%7d%s", dim, f, rst
        printf "  %s\n", du
      }
    }' "$T/meta" "$T/rows"
  note_skips
}

# ── host ──────────────────────────────────────────────────────────────────────
cmd_host() {
  local name="${ARGS[0]}"
  # Exact match first; if that finds nothing, offer near misses instead of an
  # empty table that looks like the host has never been patched.
  if ! awk -F'\t' -v h="$name" 'tolower($7)==tolower(h){f=1} END{exit !f}' "$T/rows"; then
    echo "No host named '$name' in any run." >&2
    sug=$(cut -f7 "$T/rows" | sort -u | grep -iF -- "$name" | head -5 | paste -sd' ' -)
    [ -n "$sug" ] && echo "  did you mean: $sug" >&2
    exit 1
  fi
  awk -F'\t' -v h="$name" -v bld="$BLD" -v red="$RED" -v grn="$GRN" -v dim="$DIM" -v rst="$RST" '
    FILENAME == ARGV[1] { total++; next }
    tolower($7) == tolower(h) {
      if (!hdr++) printf "%s%-16s  %-8s %-7s %-6s %4s  %-30s %7s %6s%s\n", bld, "RUN", "TAG", "PHASE", "MODE", "RC", "RESULT", "PENDING", "TOOK", rst
      d = substr($2,1,4) "-" substr($2,5,2) "-" substr($2,7,2) " " substr($3,1,2) ":" substr($3,3,2)
      took = ($11 == "-") ? "-" : $11 "s"
      col = $13 ? red : grn
      printf "%s  %-8s %-7s %-6s %4s  %s%-30s%s %7s %6s\n", d, $4, $6, $5, $8, col, $9, rst, $12, took
      seen++; if ($13) bad++; else { lastok = d }
      hist = hist ($13 ? "X" : ".")
    }
    END {
      printf "\n%s seen in %d of %d runs, flagged in %d", name_or(h), seen, total, bad
      if (lastok != "") printf ", last OK %s", lastok; else printf ", never OK"
      printf "\n"
      printf "%shistory, oldest to newest: %s   (. ok, X flagged)%s\n", dim, hist, rst
    }
    function name_or(x) { return x }' "$T/meta" "$T/rows"
  note_skips
}

# ── flagged ───────────────────────────────────────────────────────────────────
cmd_flagged() {
  awk -F'\t' -v N="$N" -v bld="$BLD" -v red="$RED" -v yel="$YEL" -v dim="$DIM" -v rst="$RST" '
    FILENAME == ARGV[1] { runs[++nr] = $1; next }
    FNR == 1 && FILENAME == ARGV[2] {
      lo = nr - N + 1; if (lo < 1) lo = 1
      for (i = lo; i <= nr; i++) idx[runs[i]] = i
    }
    FILENAME == ARGV[2] && ($1 in idx) {
      i = idx[$1]; hosts[$7] = 1
      st[$7, i] = $13 ? "X" : "."
      if ($13) { cnt[$7]++; lastm[$7] = $9 }
    }
    END {
      span = lo ".." nr
      nrun = nr - lo + 1
      w = 4; for (h in hosts) if (cnt[h] > 0 && length(h) > w) w = length(h)
      any = 0
      for (h in hosts) if (cnt[h] > 0) {
        if (!any) printf "9999\t0\t\t%s%-*s  %7s  %6s  %-*s  %s%s\n", dim, w, "HOST", "FLAGGED", "STREAK", nrun, "HIST", "LATEST FAILURE", rst | "sort -t\"\t\" -k1,1nr -k2,2nr -k3,3 | cut -f4-"
        any = 1
        streak = 0
        for (i = nr; i >= lo; i--) { if (((h, i) in st) && st[h, i] == "X") streak++; else break }
        hist = ""
        for (i = lo; i <= nr; i++) hist = hist (((h, i) in st) ? st[h, i] : "_")
        line = sprintf("%-*s  %s%7s%s  %6d  %s  %s%s%s", w, h, (streak >= 3 ? red : yel), cnt[h] "/" nrun, rst, streak, hist, red, lastm[h], rst)
        printf "%d\t%d\t%s\t%s\n", cnt[h], streak, h, line | "sort -t\"\t\" -k1,1nr -k2,2nr -k3,3 | cut -f4-"
      }
      close("sort -t\"\t\" -k1,1nr -k2,2nr -k3,3 | cut -f4-")
      if (!any) printf "Nothing flagged in the last %d runs.\n", nrun
    }' "$T/big" "$T/rows" >"$T/out"
  # The heading needs the run span, which only the table pass knew, so it is
  # printed here and the table follows.
  local first last nrun
  nrun=$(tail -n "$N" "$T/big" | wc -l)
  first=$(tail -n "$N" "$T/big" | head -1); last=$(tail -1 "$T/big")
  printf '%sflagged in the last %d runs%s  (%s .. %s)\n\n' "$BLD" "$nrun" "$RST" "$(pretty_run "$first")" "$(pretty_run "$last")"
  cat "$T/out"
  grep -q "^Nothing" "$T/out" || printf '\n%sSTREAK is flagged runs in a row up to the latest. HIST runs oldest to newest: X flagged, . ok, _ not in that run.%s\n' "$DIM" "$RST"
  note_skips
}

pretty_run() {  # 20261012-125415-tux-herdr -> 2026-10-12 12:54
  local b="$1"
  printf '%s-%s-%s %s:%s' "${b:0:4}" "${b:4:2}" "${b:6:2}" "${b:9:2}" "${b:11:2}"
}

# ── pending ───────────────────────────────────────────────────────────────────
cmd_pending() {
  awk -F'\t' -v K="$N" -v bld="$BLD" -v red="$RED" -v grn="$GRN" -v dim="$DIM" -v rst="$RST" '
    FILENAME == ARGV[1] { runs[++nr] = $1; next }
    # Only runs that actually measured something can say anything about a
    # backlog. An apply run reports UPGRADE_OK, not a count.
    { if ($12 != "-") has[$1] = 1 }
    { rows[++nrow] = $0 }
    END {
      for (i = 1; i <= nr; i++) if (runs[i] in has) sel[++ns] = runs[i]
      lo = ns - K + 1; if (lo < 1) lo = 1
      for (i = lo; i <= ns; i++) col[sel[i]] = i - lo + 1
      nc = ns - lo + 1
      if (nc < 1) { print "No run in the log recorded pending counts."; exit }
      for (j = 1; j <= nrow; j++) {
        split(rows[j], f, "\t")
        if (!(f[1] in col)) continue
        c = col[f[1]]; h = f[7]; hosts[h] = 1
        if (f[12] != "-") { v[h, c] = f[12]; sum[c] += f[12]; nh[c]++ }
        if (!(c in d)) { d[c] = substr(f[2],5,2) "-" substr(f[2],7,2); t[c] = substr(f[3],1,2) ":" substr(f[3],3,2) }
      }
      w = 4; for (h in hosts) if (length(h) > w) w = length(h)
      printf "%spending package counts, last %d dry runs%s\n\n", bld, nc, rst
      printf "%s%-*s", dim, w, ""; for (c = 1; c <= nc; c++) printf " %6s", d[c]; printf "  %6s%s\n", "", rst
      printf "%s%-*s", bld, w, "HOST"; for (c = 1; c <= nc; c++) printf " %6s", t[c]; printf "  %6s%s\n", "CHANGE", rst
      for (h in hosts) {
        first = ""; latest = -1
        for (c = 1; c <= nc; c++) if ((h, c) in v) { if (first == "") first = v[h, c]; latest = v[h, c] + 0; lastc = c }
        if (latest < 0) continue
        key = latest
        line = sprintf("%-*s", w, h)
        for (c = 1; c <= nc; c++) line = line sprintf(" %6s", ((h, c) in v) ? v[h, c] : "-")
        # Change is first known value to last known value, nothing in between.
        nk = 0; for (c = 1; c <= nc; c++) if ((h, c) in v) nk++
        if (nk < 2) chg = "-"
        else { delta = latest - first; chg = (delta > 0 ? "+" : "") delta }
        colr = (chg ~ /^\+/) ? red : ((chg ~ /^-[0-9]/) ? grn : dim)
        line = line "  " colr sprintf("%6s", chg) rst
        printf "%d\t%s\t%s\n", key + 1, h, line | "sort -t\"\t\" -k1,1nr -k2,2 | cut -f3-"
      }
      close("sort -t\"\t\" -k1,1nr -k2,2 | cut -f3-")
      printf "%s%-*s", dim, w, "total"; for (c = 1; c <= nc; c++) printf " %6d", sum[c]; printf "%s\n", rst
      printf "%s%-*s", dim, w, "hosts"; for (c = 1; c <= nc; c++) printf " %6d", nh[c]; printf "%s\n", rst
      printf "\n%sCHANGE is the first known count to the last known one. - means not measured (unreachable, or not in that run).%s\n", dim, rst
    }' "$T/big" "$T/rows"
  note_skips
}

# ── stale ─────────────────────────────────────────────────────────────────────
cmd_stale() {
  awk -F'\t' -v N="$N" -v bld="$BLD" -v red="$RED" -v dim="$DIM" -v rst="$RST" '
    FILENAME == ARGV[1] { runs[++nr] = $1; rank[$1] = nr; next }
    ($1 in rank) {
      i = rank[$1]; hosts[$7] = 1
      st[$7, i] = $13 ? "X" : "."
      if (!$13) { lok[$7] = substr($2,1,4) "-" substr($2,5,2) "-" substr($2,7,2) }
      lastm[$7] = $9; lastseen[$7] = i
    }
    END {
      lo = nr - N + 1; if (lo < 1) lo = 1
      nrun = nr - lo + 1
      w = 4
      for (h in hosts) {
        okn = 0
        for (i = lo; i <= nr; i++) if (((h, i) in st) && st[h, i] == ".") okn++
        if (okn == 0) { stale[h] = 1; if (length(h) > w) w = length(h) }
      }
      for (h in stale) any = 1
      printf "%shosts with no OK in the last %d runs%s\n\n", bld, nrun, rst
      if (!any) { print "None. Every host was seen OK at least once."; exit }
      printf "%s%-*s  %-*s  %-10s  %s%s\n", dim, w, "HOST", nrun, "HIST", "LAST OK", "LAST RESULT", rst
      for (h in stale) {
        hist = ""
        for (i = lo; i <= nr; i++) hist = hist (((h, i) in st) ? st[h, i] : "_")
        lk = (h in lok) ? lok[h] : "never"
        # Hosts that are still in the runs but failing sort by how long ago they
        # last worked; hosts that have vanished from the runs entirely get a
        # note, since silence is exactly how a host falls out unnoticed.
        res = (lastseen[h] >= lo) ? lastm[h] : "not in recent runs (last seen " pr(runs[lastseen[h]]) ": " lastm[h] ")"
        key = (h in lok) ? lok[h] : "0000"
        printf "%s\t%s\t%s\n", key, h, sprintf("%s%-*s%s  %-*s  %-10s  %s", red, w, h, rst, nrun, hist, lk, res) | "sort -t\"\t\" -k1,1 -k2,2 | cut -f3-"
      }
      close("sort -t\"\t\" -k1,1 -k2,2 | cut -f3-")
      printf "\n%sHIST: runs oldest to newest. X flagged, . ok, _ not in that run.%s\n", dim, rst
    }
    function pr(b) { return substr(b,1,4) "-" substr(b,5,2) "-" substr(b,7,2) }' "$T/big" "$T/rows"
  note_skips
}

case "$CMD" in
  runs)    cmd_runs ;;
  host)    cmd_host ;;
  flagged) cmd_flagged ;;
  pending) cmd_pending ;;
  stale)   cmd_stale ;;
esac

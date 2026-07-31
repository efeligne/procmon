#!/bin/bash

# ====================== SETTINGS ======================
SERVERS_FILE="./servers.txt"
PROCESSES_FILE="./processes.txt"
PASSWORDS_FILE="./.env"
# ======================================================

RED=$'\033[0;31m'
YELLOW=$'\033[0;33m'
NC=$'\033[0m'

WORKER_MARKER="__procmond_worker__"

COL_NAMES=(server process pids uptime state status command)

col_meta() {
  case "$1" in
  server) echo "6|Server" ;;
  process) echo "7|Process" ;;
  pids) echo "4|PIDs" ;;
  uptime) echo "6|Uptime" ;;
  state) echo "5|State" ;;
  status) echo "6|Status" ;;
  command) echo "7|Command" ;;
  esac
}

TMP_FILES_CLEANUP=()

cleanup_tmp_files() {
  local f
  for f in "${TMP_FILES_CLEANUP[@]}"; do
    rm -f -- "$f"
  done
}

trap cleanup_tmp_files EXIT INT TERM

read_list_file() {
  local FILE="$1" line
  local OUT=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" =~ ^# ]] && continue
    OUT+=("$line")
  done <"$FILE"
  echo "${OUT[@]}"
}

MAX_W=0

REPORT_FILE="report_$(date +%Y%m%d_%H%M%S).csv"
echo "server,process,pid,uptime_sec,state,status,command" >"$REPORT_FILE"

log_csv() {
  local TARGET="$1" NAME="$2" PID="$3" UPTIME="$4" STATE="$5" STATUS="$6" CMD="$7"
  local ESCAPED_TARGET="${TARGET//\"/\"\"}"
  local ESCAPED_NAME="${NAME//\"/\"\"}"
  local ESCAPED_STATE="${STATE//\"/\"\"}"
  local ESCAPED_CMD="${CMD//\"/\"\"}"
  echo "\"$ESCAPED_TARGET\",\"$ESCAPED_NAME\",\"$PID\",\"$UPTIME\",\"$ESCAPED_STATE\",\"$STATUS\",\"$ESCAPED_CMD\"" >>"$REPORT_FILE"
}

get_process_state() {
  local state

  state=$(echo "$1" | cut -c1)

  case "$state" in
  R) echo "RUNNING" ;;
  S) echo "INTERRUPTIBLE_SLEEP" ;;
  D) echo "UNINTERRUPTIBLE_SLEEP" ;;
  Z) echo "ZOMBIE_PROCESS" ;;
  T) echo "STOPPED_BY_SIGNAL" ;;
  t) echo "STOPPED_BY_DEBUGGER" ;;
  X) echo "DEAD_PROCESS" ;;
  I) echo "IDLE_KERNEL_THREAD" ;;
  K) echo "WAKEKILL_PROCESS" ;;
  W) echo "PAGING_MEMORY" ;;
  P) echo "PARKED_KERNEL_THREAD" ;;
  *) echo "UNKNOWN: '$1'" ;;
  esac
}

etime_to_seconds() {
  local t="$1"
  local days=0

  if [[ "$t" == *"-"* ]]; then
    days=$(echo "$t" | cut -d'-' -f1)
    t=$(echo "$t" | cut -d'-' -f2)
  fi

  echo "$t" | awk -F: -v d="$days" '
  {
      secs = 0
      if (NF == 3) { secs = $1*3600 + $2*60 + $3 }
      else if (NF == 2) { secs = $1*60 + $2 }
      print secs + (d * 86400)
  }'
}

get_meta() {
  local PROCESS_NAME="$1"
  local P PID FOUND CMD INFO RAW_UPTIME STATE_CODE UPTIME STATE EX

  if [ -z "${PROBE_PIDS_READY:-}" ]; then
    PROBE_PIDS=()
    local p c
    p=$(ps -p $$ -o ppid= 2>/dev/null | tr -d ' ')
    while [ -n "$p" ] && [ "$p" -gt 1 ]; do
      c=$(ps -p "$p" -o command= 2>/dev/null)
      [[ "$c" != sshd:* || "$c" == *"[listener]"* || "$c" == *"-D"* ]] && break
      PROBE_PIDS+=("$p")
      p=$(ps -p "$p" -o ppid= 2>/dev/null | tr -d ' ')
    done
    PROBE_PIDS_READY=1
  fi

  if PID=$(pgrep -f "$PROCESS_NAME"); then
    FOUND=0
    for P in $PID; do
      for EX in "${PROBE_PIDS[@]}"; do
        [ "$P" = "$EX" ] && continue 2
      done
      CMD=$(ps -p "$P" -o command= 2>/dev/null || ps -p "$P" -o args= 2>/dev/null)
      [[ "$CMD" == *"$WORKER_MARKER"* ]] && continue
      FOUND=1

      INFO=$(ps -p "$P" -o etime=,state= 2>/dev/null)

      if [[ -z "$INFO" ]]; then
        INFO=$(ps -p "$P" -o etime=,stat= 2>/dev/null)
      fi

      RAW_UPTIME=$(echo "$INFO" | awk '{print $1}')
      STATE_CODE=$(echo "$INFO" | awk '{print $2}')

      UPTIME=$(etime_to_seconds "$RAW_UPTIME")
      STATE=$(get_process_state "$STATE_CODE")

      echo "$PROCESS_NAME:$P:$UPTIME:$STATE:$CMD"
    done
    [ "$FOUND" -eq 0 ] && echo "$PROCESS_NAME:NOT_RUNNING"
  else
    echo "$PROCESS_NAME:NOT_RUNNING"
  fi
}

if [ "$1" = "--worker" ] || [ "$1" = "$WORKER_MARKER" ]; then
  shift
  for PROC in "$@"; do
    get_meta "$PROC"
  done
  exit 0
fi

COLS=(server process pids uptime state status command)

usage() {
  echo "Usage: $0 [--cols $(IFS=,; echo "${COL_NAMES[*]}")] [--exclude server,process,...]" >&2
}

normalize_col() {
  local n
  case "$1" in
  pid) n="pids" ;;
  cmd) n="command" ;;
  *) n="$1" ;;
  esac
  [[ " ${COL_NAMES[*]} " == *" $n "* ]] && echo "$n"
}

parse_cols() {
  local LIST="$1" RESULT=() c NORM
  IFS=',' read -ra PARSE_COLS <<<"$LIST"
  for c in "${PARSE_COLS[@]}"; do
    NORM=$(normalize_col "$c")
    if [ -n "$NORM" ]; then
      RESULT+=("$NORM")
    else
      echo "Warning: unknown column: $c" >&2
    fi
  done
  echo "${RESULT[@]}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cols|-c)
      if [ $# -lt 2 ]; then
        echo "Error: $1 requires a value" >&2
        usage
        exit 1
      fi
      shift
      COLS=($(parse_cols "$1"))
      shift
      if [ ${#COLS[@]} -eq 0 ]; then
        echo "Error: no valid columns specified" >&2
        usage
        exit 1
      fi
      ;;
    --exclude|-x)
      if [ $# -lt 2 ]; then
        echo "Error: $1 requires a value" >&2
        usage
        exit 1
      fi
      shift
      EXCLUDE_COLS=($(parse_cols "$1"))
      shift
      KEEP=()
      c=""
      found=""
      for c in "${COLS[@]}"; do
        found=""
        for e in "${EXCLUDE_COLS[@]}"; do
          [ "$c" = "$e" ] && found=1 && break
        done
        [ -z "$found" ] && KEEP+=("$c")
      done
      COLS=("${KEEP[@]}")
      if [ ${#COLS[@]} -eq 0 ]; then
        echo "Error: no columns left after exclusion" >&2
        usage
        exit 1
      fi
      ;;
    *)
      echo "Error: unknown argument: $1" >&2
      usage
      exit 1
      ;;
  esac
done

if [ ! -f "$PROCESSES_FILE" ]; then
  echo "Error: processes file not found: $PROCESSES_FILE"
  exit 1
fi

PROCESSES=($(read_list_file "$PROCESSES_FILE"))

if [ ${#PROCESSES[@]} -eq 0 ]; then
  echo "Error: no processes found in $PROCESSES_FILE"
  exit 1
fi

if [ ! -f "$SERVERS_FILE" ]; then
  echo "Error: servers file not found: $SERVERS_FILE"
  exit 1
fi

get_password() {
  local HOST="$1"
  if [ ! -f "$PASSWORDS_FILE" ]; then
    echo ""
    return
  fi
  grep "^${HOST}=" "$PASSWORDS_FILE" | cut -d'=' -f2-
}

ssh_run() {
  local TARGET="$1"
  local PORT="$2"
  local PASSWORD="$3"
  shift 3
  local OUT_FILE
  local ERR_FILE
  local SSH_EXIT
  local ORIG_DISPLAY="${DISPLAY:-}"
  local SSH_CMD

  local SSH_OPTS=(
    -p "$PORT"
    -o StrictHostKeyChecking=no
    -o ConnectTimeout=5
    -o PasswordAuthentication=yes
    -o "PreferredAuthentications=publickey,password"
  )

  SSH_OUTPUT=""
  SSH_ERROR_TYPE=""

  OUT_FILE=$(mktemp)
  ERR_FILE=$(mktemp)
  TMP_FILES_CLEANUP+=("$OUT_FILE" "$ERR_FILE")

  if [ -n "$PASSWORD" ]; then
    local ASKPASS_TMP
    ASKPASS_TMP=$(mktemp)
    TMP_FILES_CLEANUP+=("$ASKPASS_TMP")
    printf '#!/bin/bash\necho '\''%s'\''\n' "$PASSWORD" >"$ASKPASS_TMP"
    chmod +x "$ASKPASS_TMP"

    export SSH_ASKPASS="$ASKPASS_TMP"
    export SSH_ASKPASS_REQUIRE="force"
    export DISPLAY="${ORIG_DISPLAY:-:0}"
  else
    unset SSH_ASKPASS
    unset SSH_ASKPASS_REQUIRE
  fi

  if command -v setsid >/dev/null 2>&1; then
    SSH_CMD=(setsid -w ssh "${SSH_OPTS[@]}" "${TARGET}" "bash -s -- $WORKER_MARKER" "$@")
  else
    SSH_CMD=(ssh "${SSH_OPTS[@]}" "${TARGET}" "bash -s -- $WORKER_MARKER" "$@")
  fi

  "${SSH_CMD[@]}" <"$0" >"$OUT_FILE" 2>"$ERR_FILE"
  SSH_EXIT=$?

  if [ -n "$PASSWORD" ]; then
    rm -f "$ASKPASS_TMP"
  fi

  if [ -n "$ORIG_DISPLAY" ]; then
    export DISPLAY="$ORIG_DISPLAY"
  else
    unset DISPLAY
  fi

  SSH_OUTPUT=$(cat "$OUT_FILE")
  rm -f "$OUT_FILE"

  if [ $SSH_EXIT -ne 0 ] || [ -s "$ERR_FILE" ]; then
    local ERR_TEXT
    ERR_TEXT=$(cat "$ERR_FILE")
    rm -f "$ERR_FILE"

    if echo "$ERR_TEXT" | grep -qi "Permission denied"; then
      SSH_ERROR_TYPE="AUTH_FAILED"
    elif echo "$ERR_TEXT" | grep -qi "Connection refused\|Connection timed out\|No route to host\|Name or service not known\|Could not resolve\|Operation timed out"; then
      SSH_ERROR_TYPE="UNREACHABLE"
    else
      SSH_ERROR_TYPE="UNKNOWN"
    fi
  else
    rm -f "$ERR_FILE"
  fi
}

state_color() {
  case "$1" in
  RUNNING | INTERRUPTIBLE_SLEEP | IDLE_KERNEL_THREAD | PARKED_KERNEL_THREAD)
    echo "$NC"
    ;;
  UNINTERRUPTIBLE_SLEEP | STOPPED_BY_SIGNAL | STOPPED_BY_DEBUGGER | PAGING_MEMORY | UNKNOWN*)
    echo "$YELLOW"
    ;;
  *)
    echo "$RED"
    ;;
  esac
}

build_line() {
  local left="$1" mid="$2" right="$3" dash="$4"
  shift 4
  local line="$left"
  for w in "$@"; do
    local pads
    printf -v pads '%*s' "$((w + 2))" ''
    line+="${pads// /$dash}${mid}"
  done
  line="${line%"$mid"}${right}"
  echo "$line"
}

col_width() {
  local m
  m=$(col_meta "$1")
  echo "${m%%|*}"
}

col_header() {
  local m
  m=$(col_meta "$1")
  echo "${m#*|}"
}

col_value() {
  local col="$1" i="$2" first="$3" onepid="$4" oneupt="$5" onecmd="$6"
  case "$col" in
  server)
    if [ "$first" = "1" ]; then echo "$TARGET"; else echo ""; fi
    ;;
  process)
    if [ "$first" = "1" ]; then echo "${g_names[$i]}"; else echo ""; fi
    ;;
  pids)
    if [ "$first" = "1" ] && [ "${g_status[$i]}" = "NOT_RUNNING" ]; then
      echo "--"
    else
      echo "$onepid"
    fi
    ;;
  uptime)
    if [ "$first" = "1" ] && [ "${g_status[$i]}" = "NOT_RUNNING" ]; then
      echo "--"
    else
      echo "${oneupt}s"
    fi
    ;;
  state)
    if [ "$first" = "1" ]; then
      if [ "${g_status[$i]}" = "NOT_RUNNING" ]; then
        echo "NOT RUNNING"
      else
        echo "${g_states[$i]}"
      fi
    else
      echo ""
    fi
    ;;
  status)
    if [ "$first" = "1" ]; then
      if [ "${g_status[$i]}" = "NOT_RUNNING" ]; then
        echo "NOT RUNNING"
      else
        echo "RUNNING"
      fi
    else
      echo ""
    fi
    ;;
  command)
    if [ "$first" = "1" ] && [ "${g_status[$i]}" = "NOT_RUNNING" ]; then
      echo "--"
    elif [ -n "$onecmd" ]; then
      echo "$onecmd"
    else
      echo "-"
    fi
    ;;
  esac
}

err_col_value() {
  local col="$1" TARGET="$2" ERR="$3"
  case "$col" in
  server) echo "$TARGET" ;;
  process) echo "--" ;;
  pids) echo "--" ;;
  uptime) echo "--" ;;
  state) echo "--" ;;
  status) echo "$ERR" ;;
  command) echo "--" ;;
  esac
}

table_line() {
  build_line "$1" "$2" "$3" '─' "${colw[@]}"
}

col_total() {
  local total=0 ci
  for ci in "${!colw[@]}"; do
    total=$((total + colw[$ci]))
  done
  total=$((total + 3 * ${#colw[@]} + 1))
  [ "$total" -gt "$MAX_W" ] && MAX_W=$total
}

print_table_header() {
  local cell header="│" ci
  for ci in "${!COLS[@]}"; do
    printf -v cell " %-*s " "${colw[$ci]}" "$(col_header "${COLS[$ci]}")"
    header+="${cell}│"
  done
  printf "%s\n" "$header"
}

print_result() {
  local TARGET="$1"
  local OUTPUT="$2"

  if [ -z "$OUTPUT" ]; then
    local msg="[$TARGET] No data"
    local w=${#msg}
    [ $((w + 4)) -gt "$MAX_W" ] && MAX_W=$((w + 4))
    echo "${RED}┌─${msg//?/─}─┐${NC}"
    printf "${RED}│ %s │${NC}\n" "$msg"
    echo "${RED}└─${msg//?/─}─┘${NC}"
    log_csv "$TARGET" "-" "-" "-" "-" "NO_DATA" "-"
    return
  fi

  local r_names=() r_pids=() r_uptimes=() r_states=() r_status=() r_cmds=()
  local name pid uptime state cmd
  while IFS=: read -r name pid uptime state cmd; do
    [ -z "$name" ] && continue
    r_names+=("$name")
    r_pids+=("$pid")
    r_uptimes+=("$uptime")
    r_states+=("$state")
    r_cmds+=("$cmd")
    if [ "$pid" = "NOT_RUNNING" ]; then
      r_status+=("NOT_RUNNING")
    else
      r_status+=("RUNNING")
    fi
  done <<<"$OUTPUT"

  find_group() {
    local key="$1" i
    for i in "${!g_keys[@]}"; do
      if [ "${g_keys[$i]}" = "$key" ]; then
        echo "$i"
        return 0
      fi
    done
    return 1
  }

  local g_keys=() g_names=() g_entries=() g_states=() g_status=() g_colors=()
  local i key gidx
  for i in "${!r_names[@]}"; do
    key="${r_names[$i]}$'\x1f'${r_states[$i]}$'\x1f'${r_status[$i]}"
    if gidx=$(find_group "$key"); then
      g_entries[$gidx]+=$'\n'"${r_pids[$i]}:${r_uptimes[$i]}:${r_cmds[$i]}"
    else
      g_keys+=("$key")
      g_names+=("${r_names[$i]}")
      g_entries+=("${r_pids[$i]}:${r_uptimes[$i]}:${r_cmds[$i]}")
      g_states+=("${r_states[$i]}")
      g_status+=("${r_status[$i]}")
      if [ "${r_status[$i]}" = "NOT_RUNNING" ]; then
        g_colors+=("$RED")
      else
        g_colors+=("$(state_color "${r_states[$i]}")")
      fi
    fi
  done

  local ci col v cell
  colw=()
  for ci in "${!COLS[@]}"; do
    colw[$ci]=$(col_width "${COLS[$ci]}")
  done

  local first onepid oneupt onecmd
  for i in "${!g_names[@]}"; do
    first=1
    while IFS=: read -r onepid oneupt onecmd; do
      for ci in "${!COLS[@]}"; do
        v=$(col_value "${COLS[$ci]}" "$i" "$first" "$onepid" "$oneupt" "$onecmd")
        [ ${#v} -gt "${colw[$ci]}" ] && colw[$ci]=${#v}
      done
      first=0
    done <<<"${g_entries[$i]}"
  done

  col_total

  echo "$(table_line '┌' '┬' '┐')"
  print_table_header
  echo "$(table_line '├' '┼' '┤')"

  local ngroup=0
  for i in "${!g_names[@]}"; do
    [ "$ngroup" -gt 0 ] && echo "$(table_line '├' '┼' '┤')"
    local col="${g_colors[$i]}"
    local first=1
    while IFS=: read -r onepid oneupt onecmd; do
      local row="│"
      for ci in "${!COLS[@]}"; do
        v=$(col_value "${COLS[$ci]}" "$i" "$first" "$onepid" "$oneupt" "$onecmd")
        printf -v cell " %-*s " "${colw[$ci]}" "$v"
        row+="${col}${cell}${NC}│"
      done
      printf "%s\n" "$row"
      first=0
    done <<<"${g_entries[$i]}"
    ngroup=1
  done

  echo "$(table_line '└' '┴' '┘')"

  for i in "${!r_names[@]}"; do
    if [ "${r_status[$i]}" = "NOT_RUNNING" ]; then
      log_csv "$TARGET" "${r_names[$i]}" "-" "-" "-" "NOT_RUNNING" "-"
    else
      log_csv "$TARGET" "${r_names[$i]}" "${r_pids[$i]}" "${r_uptimes[$i]}" "${r_states[$i]}" "RUNNING" "${r_cmds[$i]}"
    fi
  done
}

print_error() {
  local TARGET="$1" ERR="$2"
  local ci col v cell
  colw=()
  for ci in "${!COLS[@]}"; do
    col="${COLS[$ci]}"
    colw[$ci]=$(col_width "$col")
    v=$(err_col_value "$col" "$TARGET" "$ERR")
    [ ${#v} -gt "${colw[$ci]}" ] && colw[$ci]=${#v}
  done

  col_total

  echo "$(table_line '┌' '┬' '┐')"
  print_table_header
  echo "$(table_line '├' '┼' '┤')"

  printf "│"
  for ci in "${!COLS[@]}"; do
    printf -v cell " %-*s " "${colw[$ci]}" "$(err_col_value "${COLS[$ci]}" "$TARGET" "$ERR")"
    printf "${RED}%s${NC}│" "$cell"
  done
  echo ""

  echo "$(table_line '└' '┴' '┘')"
}

process_target() {
  local SSH_TARGET="$1"

  if [ "$SSH_TARGET" = "localhost" ]; then
    local OUTPUT="" OUT
    for PROC in "${PROCESSES[@]}"; do
      OUT=$(get_meta "$PROC")
      OUTPUT+="$OUT"$'\n'
    done
    print_result "$SSH_TARGET" "$OUTPUT"
  else
    local HOST_ONLY="${SSH_TARGET##*@}"
    local PORT=22
    if [[ "$HOST_ONLY" == *:* ]]; then
      PORT="${HOST_ONLY##*:}"
      HOST_ONLY="${HOST_ONLY%%:*}"
    fi
    local CONN_TARGET
    if [[ "$SSH_TARGET" == *@* ]]; then
      CONN_TARGET="${SSH_TARGET%@*}@${HOST_ONLY}"
    else
      CONN_TARGET="$HOST_ONLY"
    fi
    local PASSWORD
    PASSWORD=$(get_password "$HOST_ONLY")
    ssh_run "$CONN_TARGET" "$PORT" "$PASSWORD" "${PROCESSES[@]}"

    if [ -n "$SSH_ERROR_TYPE" ]; then
      case "$SSH_ERROR_TYPE" in
      AUTH_FAILED) print_error "$SSH_TARGET" "AUTH_FAILED" ;;
      UNREACHABLE) print_error "$SSH_TARGET" "UNREACHABLE" ;;
      *) print_error "$SSH_TARGET" "SSH_ERROR" ;;
      esac
      log_csv "$SSH_TARGET" "-" "-" "-" "-" "$SSH_ERROR_TYPE" "-"
    else
      print_result "$SSH_TARGET" "$SSH_OUTPUT"
    fi
  fi
}

run_main() {
  JOB_FILES=()
  JOB_WFILES=()
  JOBS=()

  TARGETS=($(read_list_file "$SERVERS_FILE"))

  if [ -t 1 ] && [ ${#TARGETS[@]} -gt 0 ]; then
    printf 'Collecting from %d server(s)...\n' "${#TARGETS[@]}" >&2
  fi

  local T JOB_F WF
  for T in "${TARGETS[@]}"; do
    JOB_F=$(mktemp)
    WF=$(mktemp)
    TMP_FILES_CLEANUP+=("$JOB_F" "$WF")
    JOB_FILES+=("$JOB_F")
    JOB_WFILES+=("$WF")
    (
      trap - EXIT INT TERM
      START=${#TMP_FILES_CLEANUP[@]}
      trap 'for ((i=START;i<${#TMP_FILES_CLEANUP[@]};i++)); do rm -f -- "${TMP_FILES_CLEANUP[$i]}"; done' EXIT INT TERM
      process_target "$T" >"$JOB_F" 2>/dev/null
      echo "$MAX_W" >"$WF"
    ) </dev/null &
    JOBS+=($!)
  done

  local j
  for j in "${JOBS[@]}"; do
    wait "$j"
  done

  if [ -t 1 ] && [ ${#TARGETS[@]} -gt 0 ]; then
    printf 'Done.\n' >&2
  fi

  MAX_W=0
  local w
  for WF in "${JOB_WFILES[@]}"; do
    w=$(cat "$WF" 2>/dev/null)
    [ -n "$w" ] && [ "$w" -gt "$MAX_W" ] && MAX_W=$w
  done
}

if [ -t 1 ]; then
  TERM_COLS="${TERM_COLS:-$(tput cols 2>/dev/null || echo 80)}"
  OUT_TMP=$(mktemp)
  TMP_FILES_CLEANUP+=("$OUT_TMP")
  run_main
  if [ "$MAX_W" -gt "$TERM_COLS" ] && command -v less >/dev/null 2>&1; then
    [ ${#JOB_FILES[@]} -gt 0 ] && cat "${JOB_FILES[@]}" >"$OUT_TMP"
    less -RS "$OUT_TMP"
  else
    [ ${#JOB_FILES[@]} -gt 0 ] && cat "${JOB_FILES[@]}"
  fi
else
  run_main
  [ ${#JOB_FILES[@]} -gt 0 ] && cat "${JOB_FILES[@]}"
fi

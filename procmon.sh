#!/bin/bash

# ====================== SETTINGS ======================
SERVERS_FILE="./servers.txt"
PROCESSES_FILE="./processes.txt"
PASSWORDS_FILE="./.env"
# ======================================================

RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
YELLOW=$'\033[0;33m'
NC=$'\033[0m'

REPORT_FILE="report_$(date +%Y%m%d_%H%M%S).csv"
echo "server,process,pid,uptime_sec,state,status" >"$REPORT_FILE"

log_csv() {
  local TARGET="$1" NAME="$2" PID="$3" UPTIME="$4" STATE="$5" STATUS="$6"
  local ESCAPED_TARGET="${TARGET//\"/\"\"}"
  local ESCAPED_NAME="${NAME//\"/\"\"}"
  local ESCAPED_STATE="${STATE//\"/\"\"}"
  echo "\"$ESCAPED_TARGET\",\"$ESCAPED_NAME\",\"$PID\",\"$UPTIME\",\"$ESCAPED_STATE\",\"$STATUS\"" >>"$REPORT_FILE"
}

get_meta() {
  local PROCESS_NAME="$1"
  get_process_state() {
    local state

    state=$(echo "$1" | cut -c1)

    case "$state" in
    "R") echo "RUNNING" ;;
    "S") echo "INTERRUPTIBLE_SLEEP" ;;
    "D") echo "UNINTERRUPTIBLE_SLEEP" ;;
    "Z") echo "ZOMBIE_PROCESS" ;;
    "T") echo "STOPPED_BY_SIGNAL" ;;
    "t") echo "STOPPED_BY_DEBUGGER" ;;
    "X") echo "DEAD_PROCESS" ;;
    "I") echo "IDLE_KERNEL_THREAD" ;;
    "K") echo "WAKEKILL_PROCESS" ;;
    "W") echo "PAGING_MEMORY" ;;
    "P") echo "PARKED_KERNEL_THREAD" ;;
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

  if PID=$(pgrep -f "$PROCESS_NAME"); then
    for P in $PID; do
      INFO=$(ps -p "$P" -o etime=,state= 2>/dev/null)

      if [[ -z "$INFO" ]]; then
        INFO=$(ps -p "$P" -o etime=,stat= 2>/dev/null)
      fi

      RAW_UPTIME=$(echo "$INFO" | awk '{print $1}')
      STATE_CODE=$(echo "$INFO" | awk '{print $2}')

      UPTIME=$(etime_to_seconds "$RAW_UPTIME")
      STATE=$(get_process_state "$STATE_CODE")

      echo "$PROCESS_NAME:$P:$UPTIME:$STATE"
    done
  else
    echo "$PROCESS_NAME:NOT_RUNNING"
  fi
}

if [ "$1" = "--worker" ]; then
  shift
  for PROC in "$@"; do
    get_meta "$PROC"
  done
  exit 0
fi

if [ ! -f "$PROCESSES_FILE" ]; then
  echo "Error: processes file not found: $PROCESSES_FILE"
  exit 1
fi

PROCESSES=()
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ -z "$line" || "$line" =~ ^# ]] && continue
  PROCESSES+=("$line")
done <"$PROCESSES_FILE"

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

  if [ -n "$PASSWORD" ]; then
    local ASKPASS_TMP
    ASKPASS_TMP=$(mktemp)
    printf '#!/bin/bash\necho '\''%s'\''\n' "$PASSWORD" >"$ASKPASS_TMP"
    chmod +x "$ASKPASS_TMP"

    export SSH_ASKPASS="$ASKPASS_TMP"
    export SSH_ASKPASS_REQUIRE="force"
    export DISPLAY="${ORIG_DISPLAY:-:0}"

    if command -v setsid >/dev/null 2>&1; then
      setsid -w ssh \
        "${SSH_OPTS[@]}" \
        "${TARGET}" "bash -s -- --worker" "$@" <"$0" >"$OUT_FILE" 2>"$ERR_FILE"
    else
      ssh \
        "${SSH_OPTS[@]}" \
        "${TARGET}" "bash -s -- --worker" "$@" <"$0" >"$OUT_FILE" 2>"$ERR_FILE"
    fi
    SSH_EXIT=$?

    rm -f "$ASKPASS_TMP"
  else
    unset SSH_ASKPASS
    unset SSH_ASKPASS_REQUIRE

    ssh \
      "${SSH_OPTS[@]}" \
      "${TARGET}" "bash -s -- --worker" "$@" <"$0" >"$OUT_FILE" 2>"$ERR_FILE"
    SSH_EXIT=$?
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
    echo "$GREEN"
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

print_result() {
  local TARGET="$1"
  local OUTPUT="$2"

  if [ -z "$OUTPUT" ]; then
    local msg="[$TARGET] No data"
    local w=${#msg}
    echo "${RED}┌─${msg//?/─}─┐${NC}"
    printf "${RED}│ %s │${NC}\n" "$msg"
    echo "${RED}└─${msg//?/─}─┘${NC}"
    log_csv "$TARGET" "-" "-" "-" "-" "NO_DATA"
    return
  fi

  local names=() d_pids=() d_uptimes=() d_states=() d_status=() colors=()
  local c_server=${#TARGET}
  local c_name=7 c_pid=3 c_uptime=6 c_state=5 c_status=6
  [ "$c_server" -lt 6 ] && c_server=6

  while IFS=: read -r name pid uptime state; do
    [ -z "$name" ] && continue
    names+=("$name")
    [ ${#name} -gt "$c_name" ] && c_name=${#name}

    if [ "$pid" = "NOT_RUNNING" ]; then
      d_pids+=("--")
      d_uptimes+=("--")
      d_states+=("NOT RUNNING")
      d_status+=("NOT RUNNING")
      [ 10 -gt "$c_state" ] && c_state=10
      [ 11 -gt "$c_status" ] && c_status=11
      colors+=("$RED")
    else
      d_pids+=("$pid")
      d_uptimes+=("${uptime}s")
      d_states+=("$state")
      d_status+=("RUNNING")
      [ ${#pid} -gt "$c_pid" ] && c_pid=${#pid}
      local u=$((${#uptime} + 1))
      [ "$u" -gt "$c_uptime" ] && c_uptime="$u"
      [ ${#state} -gt "$c_state" ] && c_state=${#state}
      [ 7 -gt "$c_status" ] && c_status=7
      colors+=("$(state_color "$state")")
    fi
  done <<<"$OUTPUT"

  local top mid bot
  top=$(build_line '┌' '┬' '┐' '─' "$c_server" "$c_name" "$c_pid" "$c_uptime" "$c_state" "$c_status")
  mid=$(build_line '├' '┼' '┤' '─' "$c_server" "$c_name" "$c_pid" "$c_uptime" "$c_state" "$c_status")
  bot=$(build_line '└' '┴' '┘' '─' "$c_server" "$c_name" "$c_pid" "$c_uptime" "$c_state" "$c_status")

  echo "$top"
  printf "│ %-*s │ %-*s │ %-*s │ %-*s │ %-*s │ %-*s │\n" \
    "$c_server" "Server" "$c_name" "Process" "$c_pid" "PID" "$c_uptime" "Uptime" "$c_state" "State" "$c_status" "Status"
  echo "$mid"

  local i cell
  for i in "${!names[@]}"; do
    local col="${colors[$i]}" row="│"
    printf -v cell " %-*s " "$c_server" "$TARGET"
    row+="${col}${cell}${NC}│"
    printf -v cell " %-*s " "$c_name" "${names[$i]}"
    row+="${col}${cell}${NC}│"
    printf -v cell " %-*s " "$c_pid" "${d_pids[$i]}"
    row+="${col}${cell}${NC}│"
    printf -v cell " %-*s " "$c_uptime" "${d_uptimes[$i]}"
    row+="${col}${cell}${NC}│"
    printf -v cell " %-*s " "$c_state" "${d_states[$i]}"
    row+="${col}${cell}${NC}│"
    printf -v cell " %-*s " "$c_status" "${d_status[$i]}"
    row+="${col}${cell}${NC}│"
    printf "%s\n" "$row"
    log_csv "$TARGET" "${names[$i]}" \
      "$([ "${d_pids[$i]}" = "--" ] && echo "-" || echo "${d_pids[$i]}")" \
      "$([ "${d_uptimes[$i]}" = "--" ] && echo "-" || echo "${d_uptimes[$i]%s}")" \
      "$([ "${d_states[$i]}" = "NOT RUNNING" ] && echo "-" || echo "${d_states[$i]}")" \
      "$([ "${d_states[$i]}" = "NOT RUNNING" ] && echo "NOT_RUNNING" || echo "RUNNING")"
  done

  echo "$bot"
}

print_error() {
  local TARGET="$1" ERR="$2"
  local c_server=${#TARGET}
  [ "$c_server" -lt 6 ] && c_server=6
  local c_name=7 c_pid=3 c_uptime=6 c_state=5 c_status=${#ERR}
  [ "$c_state" -lt 5 ] && c_state=5
  [ "$c_status" -lt 6 ] && c_status=6

  local top mid bot
  top=$(build_line '┌' '┬' '┐' '─' "$c_server" "$c_name" "$c_pid" "$c_uptime" "$c_state" "$c_status")
  mid=$(build_line '├' '┼' '┤' '─' "$c_server" "$c_name" "$c_pid" "$c_uptime" "$c_state" "$c_status")
  bot=$(build_line '└' '┴' '┘' '─' "$c_server" "$c_name" "$c_pid" "$c_uptime" "$c_state" "$c_status")

  echo "$top"
  printf "│ %-*s │ %-*s │ %-*s │ %-*s │ %-*s │ %-*s │\n" \
    "$c_server" "Server" "$c_name" "Process" "$c_pid" "PID" "$c_uptime" "Uptime" "$c_state" "State" "$c_status" "Status"
  echo "$mid"

  local cell
  printf "│"
  printf -v cell " %-*s " "$c_server" "$TARGET"
  printf "${RED}%s${NC}│" "$cell"
  printf -v cell " %-*s " "$c_name" "--"
  printf "${RED}%s${NC}│" "$cell"
  printf -v cell " %-*s " "$c_pid" "--"
  printf "${RED}%s${NC}│" "$cell"
  printf -v cell " %-*s " "$c_uptime" "--"
  printf "${RED}%s${NC}│" "$cell"
  printf -v cell " %-*s " "$c_state" "--"
  printf "${RED}%s${NC}│" "$cell"
  printf -v cell " %-*s " "$c_status" "$ERR"
  printf "${RED}%s${NC}│" "$cell"
  echo ""

  echo "$bot"
}

while IFS= read -r SSH_TARGET || [[ -n "$SSH_TARGET" ]]; do
  if [[ -z "$SSH_TARGET" || "$SSH_TARGET" =~ ^# ]]; then
    continue
  fi

  if [ "$SSH_TARGET" = "localhost" ]; then
    OUTPUT=""
    for PROC in "${PROCESSES[@]}"; do
      OUT=$(get_meta "$PROC")
      OUTPUT+="$OUT"$'\n'
    done
    print_result "$SSH_TARGET" "$OUTPUT"
  else
    HOST_ONLY="${SSH_TARGET##*@}"
    PORT=22
    if [[ "$HOST_ONLY" == *:* ]]; then
      PORT="${HOST_ONLY##*:}"
      HOST_ONLY="${HOST_ONLY%%:*}"
    fi
    if [[ "$SSH_TARGET" == *@* ]]; then
      CONN_TARGET="${SSH_TARGET%@*}@${HOST_ONLY}"
    else
      CONN_TARGET="$HOST_ONLY"
    fi
    PASSWORD=$(get_password "$HOST_ONLY")
    ssh_run "$CONN_TARGET" "$PORT" "$PASSWORD" "${PROCESSES[@]}"

    if [ -n "$SSH_ERROR_TYPE" ]; then
      case "$SSH_ERROR_TYPE" in
      AUTH_FAILED) print_error "$SSH_TARGET" "AUTH_FAILED" ;;
      UNREACHABLE) print_error "$SSH_TARGET" "UNREACHABLE" ;;
      *) print_error "$SSH_TARGET" "SSH_ERROR" ;;
      esac
      log_csv "$SSH_TARGET" "-" "-" "-" "-" "$SSH_ERROR_TYPE"
    else
      print_result "$SSH_TARGET" "$SSH_OUTPUT"
    fi
  fi
done <"$SERVERS_FILE"

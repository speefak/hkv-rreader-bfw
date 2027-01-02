#!/usr/bin/env bash
# =============================================================================
# hkv-reader-bfw
# =============================================================================
# Version:      1.0.1
# Purpose:      Display and manage HKV data from wmbusmeters
#               - Live table view (sorted, loop mode)
#               - Background data collection via wmbusmeters (screen session)
#               - Auto-start collector when using -l / --loop
#               - Collector start/stop with -col [s|q]
#               - Collector status shown in table
#               - Manual value entry via dialog (-m / --manual)
#
# Examples:
#   ./show_hkv_status.sh -l 10 -s date          → Loop view (auto collector start)
#   ./show_hkv_status.sh -col                   → Start collector, ask to show screen session
#   ./show_hkv_status.sh -col -l 5 -s unit      → Collector + loop view
#   ./show_hkv_status.sh -col q                 → Stop collector
#   ./hkv-reader-bfw -f /path/to/custom_ids.lst -l 10 → Use custom ID file + loop
#
# Dependencies:
#   - wmbusmeters
#   - screen
#   - whiptail (manual mode only)
#   - tmux (-tmx mode only)
#   - awk, grep, date, mktemp (standard tools)
#
# Output file:  hkvs_current.jsonl
# ID list:      HKV_ID_list.lst
# =============================================================================

set -u    # Exit on use of undefined variables

# ─────────────────────────────────────────────────────────────────────────────
# Configuration – all important constants in one place
# ─────────────────────────────────────────────────────────────────────────────
readonly SCRIPT_FILE=$(readlink -f "${BASH_SOURCE[0]}")
readonly SCRIPT_NAME=$(basename "$SCRIPT_FILE")

: "${DATA_DIR:="/var/tmp"}"                                	# Directory for temporary data
readonly WMBUS_RAW_DATA_FILE="${DATA_DIR}/hkvs_current.jsonl"  	# Raw data from wmbusmeters (JSONL format)
readonly DEFAULT_ID_LIST="HKV_ID_list.lst"                  	# Default list of IDs to monitor
readonly COLLECTOR_LOG_FILE="${DATA_DIR}/hkv_collector.log"   # Collector output (shown in -tmx mode)
readonly SCREEN_SESSION_NAME="hkv-collector"                	# Screen session name for the collector

# Column widths for nicely aligned table output
readonly ID_WIDTH=8
readonly UNIT_WIDTH=4
readonly NAME_WIDTH=30
readonly FAKTOR_WIDTH=6
readonly CLASS_WIDTH=5
readonly PREV_WIDTH=8
readonly CURR_WIDTH=7
readonly DATE_WIDTH=19

readonly TMUX_TOP_MAX_LINES=30                               # Max height of the table pane in -tmx mode [lines]
readonly TMUX_LOG_MIN_LINES=11                               # Min height of the collector pane in -tmx mode [lines]
readonly DEFAULT_LOOP_INTERVAL=15                           # Default refresh interval in loop mode [seconds]

# ─────────────────────────────────────────────────────────────────────────────
# Global flags & parameters (set via command-line arguments)
# ─────────────────────────────────────────────────────────────────────────────
HKV_ID_LIST_FILE="$DEFAULT_ID_LIST"
SORT_MODE="id"
LOOP_SEC=$DEFAULT_LOOP_INTERVAL

COLLECT=false
ONLY_COLLECT=false          # Only -col without other options → attach to screen immediately
KILL_COLLECT=false
EXPORT=false
LOOP=false
CLEAR_DATA=false
MANUAL=false
TMUX_MODE=false
TMUX_LOG_PANE=""            # Pane ID of the collector log in -tmx mode
START_COLLECTOR=false       # Did this script start the collector itself?

# ─────────────────────────────────────────────────────────────────────────────
# Helper functions
# ─────────────────────────────────────────────────────────────────────────────
show_help() {
    # Short help text with examples – shown on -h/--help or invalid usage
    cat << EOF
Usage: $SCRIPT_NAME [OPTIONS]

Options:
  -col, --collect [s|q]    s|start = start collector (default)
                           q|quit|stop = stop collector
  -f, --id-file <path>     Use custom ID list file
  -s <mode>                Sort by: id|unit|name|factor|class|previous|current|date
  -l [seconds]             Loop mode (default: 15s) – auto-starts collector
                           Keys: Enter = refresh, q = quit script and collector,
                           any other key = quit script, collector keeps running
  -tmx, --tmux             Split view via tmux: table on top, collector log below
                           (implies loop mode)
  -m, --manual             Select HKV from ID list and enter values manually
  -e, --export             Export current view to file (one-time)
  -c, --clear              Delete raw data file (with confirmation)
  -h, --help               Show this help

Examples:
  $SCRIPT_NAME -l 10 -s date
  $SCRIPT_NAME -col
  $SCRIPT_NAME -col -l 5
  $SCRIPT_NAME -col q
  $SCRIPT_NAME -m
  $SCRIPT_NAME -tmx -l 10
EOF
    exit 0
}
# ─────────────────────────────────────────────────────────────────────────────
collector_is_running() {
    # Check whether the collector's screen session is active
    screen -list | grep -q "$SCREEN_SESSION_NAME"
}
# ─────────────────────────────────────────────────────────────────────────────
collector_status() {
    # Human-readable status line + return code
    if collector_is_running; then
        echo "Collector running (screen: $SCREEN_SESSION_NAME)"
        return 0
    else
        echo "Collector not running"
        return 1
    fi
}
# ─────────────────────────────────────────────────────────────────────────────
start_collector() {
    # Launch wmbusmeters in background inside a detached screen session
    local ids_pattern
    ids_pattern=$(awk 'NF && $0 !~ /^#/ {printf "%s%s", (n++?"|":""), sprintf("%08d",$1)}' "$HKV_ID_LIST_FILE")

    if [[ -z "$ids_pattern" ]]; then
        echo "ERROR: No valid IDs found in $HKV_ID_LIST_FILE" >&2
        exit 1
    fi

    echo "Starting collector in screen session: $SCREEN_SESSION_NAME"

    screen -dmS "$SCREEN_SESSION_NAME" bash -c "
        exec > >(tee '$COLLECTOR_LOG_FILE') 2>&1
        echo 'wmbusmeters collector running...'
        echo 'Stop: Ctrl+C | Detach: Ctrl+A D'
        echo ''
        echo 'HKV IDs (regex): $ids_pattern'
        echo ''
        wmbusmeters --format=json /dev/ttyUSB0:cul:t1 MyHCA bfw240radio ANYID NOKEY \\
        | while IFS= read -r line; do
            [[ \"\$line\" =~ ^[[:space:]]*\\{ ]] || continue
            if [[ \"\$line\" =~ \\\"id\\\":\\\"($ids_pattern)\\\" ]]; then
                id=\"\${BASH_REMATCH[1]}\"
                ts=\"\$(date '+%Y-%m-%d %H:%M:%S')\"
                full_line=\"\$ts \$line\"
                # Remove previous entry for same ID (last value wins)
                if [ -s '$WMBUS_RAW_DATA_FILE' ]; then
                    grep -v \\\"id\\\":\\\"\"\$id\"\\\" '$WMBUS_RAW_DATA_FILE' > '$WMBUS_RAW_DATA_FILE'.tmp || true
                    mv '$WMBUS_RAW_DATA_FILE'.tmp '$WMBUS_RAW_DATA_FILE'
                fi
                echo \"\$full_line\" >> '$WMBUS_RAW_DATA_FILE'
                echo \"\$full_line\"
                echo \"\"
            fi
        done
    "

    sleep 2   # Give screen some time to start
    collector_status
}
# ─────────────────────────────────────────────────────────────────────────────
ask_show_session() {
    # Attach on y/Y or timeout (3s); any other key incl. Enter: no
    local answer="" rc=0
    read -r -n 1 -t 3 -p "Show collector screen session? [y/N] (auto yes in 3s): " answer || rc=$?
    echo ""
    (( rc > 128 )) || [[ "$answer" =~ ^[yY]$ ]]
}
# ─────────────────────────────────────────────────────────────────────────────
stop_collector() {
    # Gracefully terminate the screen session
    if collector_is_running; then
        echo "Stopping collector session: $SCREEN_SESSION_NAME"
        screen -S "$SCREEN_SESSION_NAME" -X quit
        sleep 1
        if collector_is_running; then
            echo "Could not stop session – try manually:"
            echo "  screen -S $SCREEN_SESSION_NAME -X quit"
        else
            echo "→ Collector stopped"
        fi
    else
        echo "No collector running (session not found)"
    fi
}
# ─────────────────────────────────────────────────────────────────────────────
manual_entry() {
    # Select an HKV from the ID list and enter its values via dialog
    command -v whiptail >/dev/null || { echo "ERROR: whiptail not installed (apt install whiptail)" >&2; exit 1; }
    [[ -r "$HKV_ID_LIST_FILE" ]] || { echo "ERROR: Cannot read $HKV_ID_LIST_FILE" >&2; exit 1; }

    local line raw_id unit name id padded entry prev current choice="" tmp pad
    local -a menu_items
    local -A old_prev old_curr

    while true; do
        menu_items=()

        # Build menu from ID list, including stored values
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ -z "$line" || "$line" =~ ^[[:space:]]*# || "$line" =~ ^ID[[:space:]] ]] && continue

            read -r raw_id unit name _ <<< "$line"
            id=$(echo "$raw_id" | tr -d '[:space:]' | sed 's/^0*//')
            [[ ! "$id" =~ ^[0-9]{6,8}$ ]] && continue

            printf -v padded '%08d' "$((10#$id))"
            entry=$(grep -F "\"id\":\"$padded\"" "$WMBUS_RAW_DATA_FILE" 2>/dev/null | tail -n 1)
            old_prev[$id]=$(echo "$entry" | grep -oP '(?<="prev_hca":)\d+')
            old_curr[$id]=$(echo "$entry" | grep -oP '(?<="current_hca":)\d+')

            # Fixed-width columns; pad name by character count (printf counts bytes, breaks umlauts)
            name=${name:-unknown}
            name=${name:0:$NAME_WIDTH}
            printf -v pad '%*s' $((NAME_WIDTH - ${#name})) ''
            printf -v entry "Unit %-${UNIT_WIDTH}s | %s%s | %${PREV_WIDTH}s / %${CURR_WIDTH}s" \
                "${unit:----}" "$name" "$pad" "${old_prev[$id]:----}" "${old_curr[$id]:----}"
            menu_items+=("$id" "$entry")
        done < "$HKV_ID_LIST_FILE"

        [[ ${#menu_items[@]} -eq 0 ]] && { echo "ERROR: No valid IDs found in $HKV_ID_LIST_FILE" >&2; exit 1; }

        choice=$(whiptail --title "Manual entry" --cancel-button "Done" --default-item "$choice" \
            --menu "Select HKV (previous / current):" 20 80 12 "${menu_items[@]}" 3>&1 1>&2 2>&3) || break

        # Previous value (repeat until numeric, cancel returns to menu)
        prev=${old_prev[$choice]}
        while true; do
            prev=$(whiptail --title "HKV $choice" --inputbox "Previous value:" 10 50 "$prev" 3>&1 1>&2 2>&3) || continue 2
            [[ "$prev" =~ ^[0-9]+$ ]] && break
        done

        current=${old_curr[$choice]}
        while true; do
            current=$(whiptail --title "HKV $choice" --inputbox "Current value:" 10 50 "$current" 3>&1 1>&2 2>&3) || continue 2
            [[ "$current" =~ ^[0-9]+$ ]] && break
        done

        # Replace existing entry for this ID, same line format as the collector
        printf -v padded '%08d' "$((10#$choice))"
        tmp=$(mktemp "${WMBUS_RAW_DATA_FILE}.XXXXXX") || exit 1
        [[ -f "$WMBUS_RAW_DATA_FILE" ]] && grep -vF "\"id\":\"$padded\"" "$WMBUS_RAW_DATA_FILE" > "$tmp"
        printf '%s {"id":"%s","current_hca":%d,"prev_hca":%d,"source":"manual"}\n' \
            "$(date '+%Y-%m-%d %H:%M:%S')" "$padded" "$((10#$current))" "$((10#$prev))" >> "$tmp"
        chmod 644 "$tmp"
        mv "$tmp" "$WMBUS_RAW_DATA_FILE" || { rm -f "$tmp"; echo "ERROR: Cannot write $WMBUS_RAW_DATA_FILE" >&2; exit 1; }
    done
}
# ─────────────────────────────────────────────────────────────────────────────
parse_arguments() {
    # Parse all command-line arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -col|--collect)
                case "${2:-}" in
                    s|start)     COLLECT=true; shift ;;
                    q|quit|stop) KILL_COLLECT=true; shift ;;
                    *)           COLLECT=true ;;
                esac
                ;;
            -f|--id-file)
                shift
                [[ $# -eq 0 ]] && { echo "Error: -f requires path" >&2; exit 1; }
                HKV_ID_LIST_FILE="$1"
                ;;
            -h|--help)                show_help ;;
            -e|--export)              EXPORT=true ;;
            -m|--manual)              MANUAL=true ;;
            -tmx|--tmux)
                TMUX_MODE=true
                LOOP=true
                COLLECT=true
                ;;
            -l|--loop)
                LOOP=true
                COLLECT=true
                if [[ ${2:-} =~ ^[0-9]+$ ]]; then
                    LOOP_SEC="$2"
                    shift
                fi
                ;;
            -c|--clear)               CLEAR_DATA=true ;;
            -s)
                shift
                [[ $# -eq 0 ]] && { echo "Error: -s requires sort mode" >&2; exit 1; }
                SORT_MODE="$1"
                ;;
            *)  echo "Unknown parameter: $1" >&2
                echo "Use -h for help" >&2
                exit 1 ;;
        esac
        shift
    done

    SORT_MODE=$(echo "$SORT_MODE" | tr '[:upper:]' '[:lower:]')

    # Special case: only -col → attach to screen immediately
    if [[ $COLLECT = true && $LOOP = false && $EXPORT = false && $CLEAR_DATA = false ]]; then
        ONLY_COLLECT=true
    fi
}
# ─────────────────────────────────────────────────────────────────────────────
get_sort_settings() {
    # Return: sort key, numeric sort?, reverse sort?
    case "$SORT_MODE" in
        id)         echo "1 false false" ;;
        unit)       echo "2 false false" ;;
        name)       echo "3 false false" ;;
        factor)     echo "4 true  true"  ;;
        class)      echo "5 false false" ;;
        previous)   echo "6 true  true"  ;;
        curr|current) echo "7 true  true"  ;;
        date)       echo "9 true  true"  ;;
        *)          echo "Invalid sort mode: $SORT_MODE" >&2; exit 1 ;;
    esac
}
# ─────────────────────────────────────────────────────────────────────────────
create_data_table() {
    # Read raw data + ID list → create sortable TSV table
    local tmpfile total_known=0 with_values=0
    tmpfile=$(mktemp) || exit 1

    declare -A hkv_data   # Cache: latest values per ID

    # Load raw data (newest line per ID wins)
    if [[ -s "$WMBUS_RAW_DATA_FILE" ]]; then
        while IFS= read -r line; do
            [[ -z "$line" ]] && continue
            ts="${line:0:19}"
            json="${line:20}"
            [[ ! "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}$ ]] && continue

            raw_id=$(echo "$json" | grep -oP '(?<="id":")[^"]+' || continue)
            id=$(echo "$raw_id" | sed 's/^0*//')
            current=$(echo "$json" | grep -oP '(?<="current_hca":)\d+' || echo "0")
            prev=$(echo "$json" | grep -oP '(?<="prev_hca":)\d+' || echo "0")

            hkv_data["$id"]="$prev"$'\t'"$current"$'\t'"$ts"
        done < "$WMBUS_RAW_DATA_FILE"
    fi

    # Combine with known ID list
    while IFS= read -r line; do
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# || "$line" =~ ^ID[[:space:]] ]] && continue

        read -r raw_id unit name factor class _ <<< "$line"
        id=$(echo "$raw_id" | tr -d '[:space:]' | sed 's/^0*//')
        [[ ! "$id" =~ ^[0-9]{6,8}$ ]] && continue

        ((total_known++))

        # Trim whitespace
        unit=${unit##*[[:space:]]}   unit=${unit%%[[:space:]]*}
        name=${name##*[[:space:]]}   name=${name%%[[:space:]]*}
        factor=${factor##*[[:space:]]} factor=${factor%%[[:space:]]*}
        class=${class##*[[:space:]]}   class=${class%%[[:space:]]*}

        : "${name:=unknown}" "${factor:="---"}" "${class:="---"}"

        if [[ -v hkv_data[$id] ]]; then
            IFS=$'\t' read -r prev current ts <<< "${hkv_data[$id]}"
            ((with_values++))
        else
            prev="---" current="---" ts="---"
        fi

        # Sortable timestamp (YYYYMMDDHHMMSS)
        ts_sort="00000000000000"
        if [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]; then
            ts_sort="${ts:0:4}${ts:5:2}${ts:8:2}${ts:11:2}${ts:14:2}${ts:17:2}"
        fi

        printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
            "$id" "$unit" "$name" "$factor" "$class" "$prev" "$current" "$ts" "$ts_sort"
    done < "$HKV_ID_LIST_FILE" > "$tmpfile"

    echo "$tmpfile" "$total_known" "$with_values"
}
# ─────────────────────────────────────────────────────────────────────────────
resize_tmux_pane() {
    # Fit the table pane to its content (down to the "Next refresh" line)
    local height=$(( $1 + 8 )) total_height max_height   # 8 = lines around the data rows

    total_height=$(tmux display-message -p -t "$TMUX_PANE" '#{pane_height}')
    if [[ -n "$TMUX_LOG_PANE" ]]; then
        (( total_height += $(tmux display-message -p -t "$TMUX_LOG_PANE" '#{pane_height}') + 1 ))
    fi

    max_height=$(( total_height - TMUX_LOG_MIN_LINES - 1 ))   # 1 = pane border
    (( max_height > TMUX_TOP_MAX_LINES )) && max_height=$TMUX_TOP_MAX_LINES
    (( height > max_height )) && height=$max_height

    if [[ -z "$TMUX_LOG_PANE" ]]; then
        # Lower pane: live view of the collector output, focus stays on the table
        TMUX_LOG_PANE=$(tmux split-window -d -v -l $(( total_height - height - 1 )) -t "$TMUX_PANE" \
            -P -F '#{pane_id}' tail -n 1000 -F "$COLLECTOR_LOG_FILE")
    else
        tmux resize-pane -t "$TMUX_PANE" -y "$height"
    fi
}
# ─────────────────────────────────────────────────────────────────────────────
print_table() {
    # Render formatted table including status and summary
    local tmpfile=$1 total_known=$2 with_values=$3

    clear 2>/dev/null || true

    # Collector status line
    if collector_is_running; then
        printf "Collector status: running   (live log: screen -r %s)" "$SCREEN_SESSION_NAME"
        $LOOP && printf " | Refresh every %d seconds" "$LOOP_SEC"
        echo ""
    else
        echo "Collector status: NOT running   → Start: ./$SCRIPT_NAME -col"
    fi
    echo ""

    # Table header
    printf "%${ID_WIDTH}s | %${UNIT_WIDTH}s | %-${NAME_WIDTH}s | %${FAKTOR_WIDTH}s | %-${CLASS_WIDTH}s | %${PREV_WIDTH}s | %${CURR_WIDTH}s | %-${DATE_WIDTH}s\n" \
        "ID" "Unit" "Name" "Factor" "Class" "previous" "current" "last update"

    printf "%s\n" "────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────"

    # Get sorting parameters
    read sort_key sort_num sort_rev <<< "$(get_sort_settings)"

    local sort_opts=""
    $sort_num && sort_opts+="-n "
    $sort_rev && sort_opts+="-r "

    # Sort and print formatted rows
    sort -t $'\t' -k"${sort_key},${sort_key}" ${sort_opts} "$tmpfile" \
    | while IFS=$'\t' read -r id unit name factor class prev current ts _; do
        printf "%${ID_WIDTH}s | %${UNIT_WIDTH}s | %-${NAME_WIDTH}s | %${FAKTOR_WIDTH}s | %-${CLASS_WIDTH}s | %${PREV_WIDTH}s | %${CURR_WIDTH}s | %-${DATE_WIDTH}s\n" \
            "$id" "$unit" "${name:0:$NAME_WIDTH}" "$factor" "$class" "$prev" "$current" "$ts"
    done

    printf "%s\n" "────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────"
    echo "Total known HKVs     : $total_known"
    echo "HKVs with values     : $with_values / $total_known"

    rm -f "$tmpfile"
}

# ─────────────────────────────────────────────────────────────────────────────
# Main program flow
# ─────────────────────────────────────────────────────────────────────────────

parse_arguments "$@"

# ── tmux mode: restart inside a new tmux session if necessary ───
if $TMUX_MODE && ! $KILL_COLLECT; then
    command -v tmux >/dev/null || { echo "ERROR: tmux not installed (apt install tmux)" >&2; exit 1; }

    if [[ -z "${TMUX:-}" ]]; then
        # Check early, errors would vanish with the closing tmux window
        get_sort_settings >/dev/null || exit 1
        [[ -r "$HKV_ID_LIST_FILE" ]] || { echo "ERROR: Cannot read $HKV_ID_LIST_FILE" >&2; exit 1; }
        exec tmux new-session -s "hkv-reader-$$" -c "$PWD" \
            "$(printf '%q ' env "DATA_DIR=$DATA_DIR" bash "$SCRIPT_FILE" "$@")"
    fi
fi

# ── Handle one-time actions first ───────────────────────────────
if $CLEAR_DATA; then
    if [[ -f "$WMBUS_RAW_DATA_FILE" ]]; then
        echo "Delete file $WMBUS_RAW_DATA_FILE ? (y/N)"
        read -r confirm
        [[ "$confirm" =~ ^[yY]$ ]] && rm -f "$WMBUS_RAW_DATA_FILE" && echo "→ Deleted." || echo "→ Cancelled."
    else
        echo "No raw data file present."
    fi
fi

if $KILL_COLLECT; then
    stop_collector
    exit 0
fi

# ── Manual value entry ──────────────────────────────────────────
if $MANUAL; then
    manual_entry
fi

# ── Start collector if requested ────────────────────────────────
if $COLLECT || $LOOP; then
    if ! collector_is_running; then
        start_collector
        START_COLLECTOR=true

        if ! $TMUX_MODE && collector_is_running && ask_show_session; then
            echo "Opening collector session (detach: Ctrl+A D)..."
            screen -r "$SCREEN_SESSION_NAME"
        fi
    elif $ONLY_COLLECT; then
        echo "Opening collector session (live output)..."
        exec screen -r "$SCREEN_SESSION_NAME"
    fi

    $ONLY_COLLECT && exit 0
fi

# ── Display logic ───────────────────────────────────────────────
if $LOOP; then
    # Trap ensures clean shutdown (especially important when we auto-started collector)
    trap '
        if [[ "$START_COLLECTOR" = true ]]; then
            echo "Stopping auto-started collector..."
            screen -S "$SCREEN_SESSION_NAME" -X quit 2>/dev/null
            pkill -f "wmbusmeters.*$SCREEN_SESSION_NAME" 2>/dev/null
        fi
        [[ -n "$TMUX_LOG_PANE" ]] && tmux kill-pane -t "$TMUX_LOG_PANE" 2>/dev/null
        exit 0
    ' INT TERM EXIT

    while true; do
        read tmpfile total_known with_values < <(create_data_table)
        if $TMUX_MODE; then
            resize_tmux_pane "$total_known"
            window_size=$(tmux display-message -p -t "$TMUX_PANE" '#{window_width}x#{window_height}')
        fi
        print_table "$tmpfile" "$total_known" "$with_values"

        COUNTDOWN=$LOOP_SEC
        while (( COUNTDOWN >= 0 )); do
            # Redraw and refit immediately if the terminal window was resized
            if $TMUX_MODE && [[ $(tmux display-message -p -t "$TMUX_PANE" '#{window_width}x#{window_height}') != "$window_size" ]]; then
                break
            fi
            echo -ne "\rNext refresh in ${COUNTDOWN}s  (Enter = now, q = quit all, other key = exit): "
            if read -n 1 -t 1 -s key; then
                if [[ -z "$key" || "$key" == $'\n' ]]; then
                    echo -e "\nRefreshing now...\e[K"
                    break
                elif [[ "$key" == [qQ] ]]; then
                    echo -e "\nQuitting script and collector..."
                    stop_collector
                    START_COLLECTOR=false
                    exit 0
                else
                    echo -e "\nExiting loop mode, collector keeps running..."
                    START_COLLECTOR=false
                    exit 0
                fi
            fi
            ((COUNTDOWN--))
        done
    done
else
    # One-time display
    read tmpfile total_known with_values < <(create_data_table)
    print_table "$tmpfile" "$total_known" "$with_values"

    if $EXPORT; then
        REPORT_FILE="hkv_status_$(date +%Y-%m-%d_%H%M).txt"
        # Generate fresh output in case new data arrived meanwhile
        read tmpfile total_known with_values < <(create_data_table)
        print_table "$tmpfile" "$total_known" "$with_values" > "$REPORT_FILE"
        echo "Output saved to: $REPORT_FILE"
    fi
fi

exit 0

# =============================================================================
# Changelog
# =============================================================================
# 1.0.1 (2026-12-31)
#   - Loop mode: q quits script and collector, any other key quits the
#     script only (collector keeps running)
#
# 1.0.0 (2026-12-31)
#   - tmux mode: lower pane shows the collector log (tail) instead of
#     attaching to screen, no more missing lines after resizing
#   - tmux mode: panes are refitted immediately on window resize
#
# 0.16 (2026-12-31)
#   - tmux mode: fixed collector output not being visible from the top of
#     the lower pane
#
# 0.15 (2026-12-31)
#   - tmux mode: table pane ends at the "Next refresh" line, limited by
#     TMUX_TOP_MAX_LINES; collector pane uses the remaining space
#
# 0.14 (2026-12-31)
#   - Added -tmx / --tmux: split view with table on top and collector
#     screen session in a 5-line pane below
#
# 0.13 (2026-12-31)
#   - Manual mode: aligned menu columns, including names with umlauts
#
# 0.12 (2026-12-31)
#   - Screen session prompt: attach only on y/Y or timeout (3s),
#     Enter or any other key skips
#
# 0.11 (2026-12-31)
#   - Merged collector start/stop into -col [s|start|q|quit|stop]
#   - Removed -kill-col / --kill-collector
#   - Added prompt to show the screen session after collector start
#
# 0.10 (2026-12-31)
#   - Fixed help text showing the variable instead of the script name
#   - Added manual mode (-m / --manual) with whiptail dialogs
# =============================================================================

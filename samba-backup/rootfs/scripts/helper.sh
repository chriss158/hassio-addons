#!/command/with-contenv bashio
# shellcheck shell=bash

declare RUN_LOG_FILE="/tmp/samba_backup.run.log"
declare RUN_LOG_ORIG_FD=""
declare RUN_LOG_TEE_PID=""

# ------------------------------------------------------------------------------
# Start recording the log messages of a backup run.
#
# bashio writes all log messages to the file descriptor stored in $LOG_FD.
# During the run, this descriptor is redirected to a tee which writes the
# messages to the original output and additionally to the run log file.
# ------------------------------------------------------------------------------
function start-run-log {
    : > "$RUN_LOG_FILE"

    RUN_LOG_ORIG_FD="$LOG_FD"
    exec {LOG_FD}> >(tee -a "$RUN_LOG_FILE" >&"$RUN_LOG_ORIG_FD")
    RUN_LOG_TEE_PID=$!
}

# ------------------------------------------------------------------------------
# Stop recording and restore the original log output.
# Must not be called in a subshell.
# ------------------------------------------------------------------------------
function stop-run-log {
    [ -z "$RUN_LOG_ORIG_FD" ] && return 0

    exec {LOG_FD}>&-
    LOG_FD="$RUN_LOG_ORIG_FD"
    RUN_LOG_ORIG_FD=""

    # make sure tee has written everything to the run log file
    wait "$RUN_LOG_TEE_PID" 2>/dev/null
    return 0
}

# ------------------------------------------------------------------------------
# Read the recorded messages of the last run (without colors, log level and
# debug messages), shortened to the last 20 lines and at most 2000 characters.
#
# Returns the messages on stdout, one per line: "[YY-MM-DD HH:MM:SS] message"
# ------------------------------------------------------------------------------
function read-run-log {
    local messages=""
    local max_chars=2000

    if [ -f "$RUN_LOG_FILE" ]; then
        # multi-line messages get the timestamp of the message they belong to
        messages=$(sed -e "s/"$'\e'"\[[0-9;]*m//g" "$RUN_LOG_FILE" | awk '
            /^\[[0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]\] [A-Z]+: / {
                ts = substr($0, 1, 19)
                rest = substr($0, 21)
                level = rest
                sub(/:.*/, "", level)
                skip = (level == "DEBUG" || level == "TRACE")
                if (!skip) print ts " " substr(rest, length(level) + 3)
                next
            }
            !skip && ts != "" && NF { print ts " " $0 }
        ' | tail -n 20)
    fi

    # drop the oldest lines until the limit is met
    while (( ${#messages} > max_chars )) && [[ "$messages" == *$'\n'* ]]; do
        messages=${messages#*$'\n'}
    done
    (( ${#messages} > max_chars )) && messages=${messages: -max_chars}

    echo "$messages"
}

# ------------------------------------------------------------------------------
# Create the backup name by replacing all name patterns.
#
# Returns the final name on stdout
# ------------------------------------------------------------------------------
function generate-backup-name {
    local name
    local theversion
    local thetype
    local thedate

    if [ -n "$BACKUP_NAME" ]; then
        # get all values
        theversion=$(ha core info --raw-json | jq -r .data.version)
        [[ -n "$EXCLUDE_APPS" || -n "$EXCLUDE_FOLDERS" ]] && thetype="Partial" || thetype="Full"
        thedate=$(date +'%Y-%m-%d %H:%M')

        # replace the string patterns with the real values
        name="$BACKUP_NAME"
        name=${name/\{version\}/$theversion}
        name=${name/\{type\}/$thetype}
        name=${name/\{date\}/$thedate}
    else
        name="Samba Backup $(date +'%Y-%m-%d %H:%M')"
    fi

    echo "$name"
}

# ------------------------------------------------------------------------------
# Create a valid filename by replacing all forbidden characters.
#
# Arguments
#  $1 The original name
#
# Returns the final name on stdout
# ------------------------------------------------------------------------------
function generate-filename {
    local input="${1}"
    local prefix

    declare -a forbidden=('\/' '\\' '\<' '\>' '\:' '\"' '\|' '\?' '\*' '\.' '\..' '\ ' '\-')
    for fc in "${forbidden[@]}"; do
        input=${input//$fc/_}
    done

    prefix=${input:0:13}
    [ "$prefix" = "Samba_Backup_" ] && echo "${input}" || echo "Samba_Backup_${input}"
}

# ------------------------------------------------------------------------------
# Run a command and log its output (debug or warning).
#
# Arguments
#  $1 The command to run
#
# Returns 1 in case the command failed
# ------------------------------------------------------------------------------
function run-and-log {
    local cmd="$1"
    local result

    if result=$(eval "$cmd"); then
        [ -n "$result" ] && bashio::log.debug "$result"
    else
        bashio::log.warning "$result"
        return 1
    fi

    return 0
}

# ------------------------------------------------------------------------------
# Checks if input is an extended trigger.
#
# Arguments
#  $1 The input to check
#
# Returns 0 (true) or 1 (false)
# ------------------------------------------------------------------------------
function is-extended-trigger {
    local input=${1}
    local cmd

    if cmd=$(echo "$input" | jq -r '.command' 2>/dev/null); then
        [ "$cmd" = "trigger" ] && return 0
    fi

    return 1
}


# ------------------------------------------------------------------------------
# Wake host with WOL
#
# Arguments
#  $1 Host mac address
# ------------------------------------------------------------------------------
function wake-host {
    local host_mac=${1}
    bashio::log.info $(awake "$host_mac")    
}

# ------------------------------------------------------------------------------
# Check if host is online
#
# Arguments
#  $1 Host
#
# Returns 0 if host is online
# Returns 1 if host is offline
# Returns 2 if host is unkown
# ------------------------------------------------------------------------------
function is-host-online {
    local host=${1}
    local timeout_seconds=1

    ping_output=$(ping -c 1 -W $timeout_seconds "$host" 2>&1)
    exit_code=$?

    if [[ "$ping_output" == *"ping: bad address"* ]]; then
        bashio::log.fatal "The provided host '$host' cannot be found. If you've specified a DNS name, please try using an IP address instead."
        return 2
    fi       

    return $exit_code
}

# ------------------------------------------------------------------------------
# Wait for host to power up
#
# Arguments
#  $1 Host
#
# Returns 0 if host come up within 100 tries. 
# Returns 1 if host didn't come up after 100 tries
# Returns 2 if host is unkown
# ------------------------------------------------------------------------------
function wait-for-host-online {
    local host=${1}
    local wait_seconds=1 
    local max_tries=100
    local exit_code

    for ((try = 1; try <= max_tries; try++)); do
        bashio::log.info "Waiting for $host to power up ($try/$max_tries)..."
        
        ping_output=$(is-host-online "$host")
        exit_code=$?

        if [ $exit_code -eq 0 ]; then
            bashio::log.info "$host is up."
            return 0
        elif [ $exit_code -eq 2 ]; then
            return 2
        else
            sleep $wait_seconds
        fi
    done

    bashio::log.warning "Timed out waiting for $host to come up."
    return 1
}
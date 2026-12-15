#!/bin/bash

set -eo pipefail
shopt -s nullglob

# The binary is built for x86-64-v2 with PCLMULQDQ (SSE4.2, SSSE3, POPCNT): -DX86_ARCH_LEVEL=2, the level of the
# ClickHouse 25.8 builds. On an older CPU (or a VM with a minimal CPU model such as kvm64 or qemu64) the binary is
# killed by SIGILL before it prints anything, and the rest of this script would hide it: the container would stop
# with an empty log or a wrong reason. So run the binary once and explain. The check looks at the binary, not at
# /proc/cpuinfo: a hypervisor may hide the flag of an instruction that still runs.
# Inside a command substitution bash does not print its own "Illegal instruction" line.
clickhouse_status=$(clickhouse --version >/dev/null 2>&1 || echo $?)
if [ "$clickhouse_status" = 132 ]; then  # 128 + SIGILL
    cpu_flags=""
    missing_flags=""
    if [ "$(uname -m)" = x86_64 ]; then
        cpu_flags=$(grep -m1 '^flags' /proc/cpuinfo | cut -d: -f2 || true)
    fi
    # No flags line (an emulator shows the cpuinfo of its host): list nothing rather than every flag.
    if [ -n "$cpu_flags" ]; then
        for flag in pni ssse3 sse4_1 sse4_2 popcnt cx16 lahf_lm pclmulqdq; do
            case " $cpu_flags " in
                *" $flag "*) ;;
                *) missing_flags="$missing_flags $flag" ;;
            esac
        done
    fi
    {
        echo "Образ ClickHouse требует CPU уровня x86-64-v2 с PCLMULQDQ (SSE4.2, SSSE3, POPCNT). Этот процессор не может выполнить бинарь: clickhouse завершён сигналом SIGILL (Illegal instruction)."
        if [ -n "$missing_flags" ]; then
            echo "Не хватает флагов CPU (/proc/cpuinfo):$missing_flags"
        fi
        echo "Для VM: смените тип CPU на host или на модель с SSE4.2, POPCNT и PCLMULQDQ (минимальные модели вроде kvm64 и qemu64 их не дают)."
    } >&2
    exit 1
fi

DO_CHOWN=1
if [[ "${CLICKHOUSE_RUN_AS_ROOT:=0}" = "1" || "${CLICKHOUSE_DO_NOT_CHOWN:-0}" = "1" ]]; then
    DO_CHOWN=0
fi

# support `docker run --user=xxx:xxxx`
if [[ "$(id -u)" = "0" ]]; then
    if [[ "$CLICKHOUSE_RUN_AS_ROOT" = 1 ]]; then
        USER=0
        GROUP=0
    else
        USER="${CLICKHOUSE_UID:-"$(id -u clickhouse)"}"
        GROUP="${CLICKHOUSE_GID:-"$(id -g clickhouse)"}"
    fi
    # The same as in docker/server/entrypoint.sh: the image has the full clickhouse binary,
    # so `clickhouse su` drops privileges without gosu/su-exec.
    gosu="clickhouse su $USER:$GROUP"
else
    USER="$(id -u)"
    GROUP="$(id -g)"
    gosu=""
    DO_CHOWN=0
fi

# The configuration file can be written in any of the supported formats.
if [ -z "$KEEPER_CONFIG" ]; then
    KEEPER_CONFIG=/etc/clickhouse-keeper/keeper_config.xml
    for candidate in /etc/clickhouse-keeper/keeper_config.xml /etc/clickhouse-keeper/keeper_config.yaml /etc/clickhouse-keeper/keeper_config.yml; do
        if [ -f "$candidate" ]; then
            KEEPER_CONFIG="$candidate"
            break
        fi
    done
fi

if [ -f "$KEEPER_CONFIG" ] && ! $gosu test -f "$KEEPER_CONFIG" -a -r "$KEEPER_CONFIG"; then
    echo "Configuration file '$KEEPER_CONFIG' isn't readable by user with id '$USER'"
    exit 1
fi

DATA_DIR="${CLICKHOUSE_DATA_DIR:-/var/lib/clickhouse}"
LOG_DIR="${LOG_DIR:-/var/log/clickhouse-keeper}"
COORDINATION_DIR="${DATA_DIR}/coordination"
COORDINATION_LOG_DIR="${DATA_DIR}/coordination/log"
COORDINATION_SNAPSHOT_DIR="${DATA_DIR}/coordination/snapshots"
CLICKHOUSE_WATCHDOG_ENABLE=${CLICKHOUSE_WATCHDOG_ENABLE:-0}

for dir in "$DATA_DIR" \
  "$LOG_DIR" \
  "$TMP_DIR" \
  "$COORDINATION_DIR" \
  "$COORDINATION_LOG_DIR" \
  "$COORDINATION_SNAPSHOT_DIR"
do
    # check if variable not empty
    [ -z "$dir" ] && continue
    # ensure directories exist
    if ! mkdir -p "$dir"; then
        echo "Couldn't create necessary directory: $dir"
        exit 1
    fi

    if [ "$DO_CHOWN" = "1" ]; then
        # ensure proper directories permissions
        # but skip it for if directory already has proper premissions, cause recursive chown may be slow
        if [ "$(stat -c %u "$dir")" != "$USER" ] || [ "$(stat -c %g "$dir")" != "$GROUP" ]; then
            chown -R "$USER:$GROUP" "$dir"
        fi
    elif ! $gosu test -d "$dir" -a -w "$dir" -a -r "$dir"; then
        echo "Necessary directory '$dir' isn't accessible by user with id '$USER'"
        exit 1
    fi
done

# if no args passed to `docker run` or first argument start with `--`, then the user is passing clickhouse-server arguments
if [[ $# -lt 1 ]] || [[ "$1" == "--"* ]]; then
    # Watchdog is launched by default, but does not send SIGINT to the main process,
    # so the container can't be finished by ctrl+c
    export CLICKHOUSE_WATCHDOG_ENABLE

    cd "${DATA_DIR}"

    # There is a config file. It is already tested with gosu (if it is readably by keeper user)
    if [ -f "$KEEPER_CONFIG" ]; then
        exec $gosu clickhouse-keeper --config-file="$KEEPER_CONFIG" "$@"
    fi

    # There is no config file. Will use embedded one
    exec $gosu clickhouse-keeper --log-file="$LOG_PATH" --errorlog-file="$ERROR_LOG_PATH" "$@"
fi

# Otherwise, we assume the user want to run his own process, for example a `bash` shell to explore this image
exec "$@"

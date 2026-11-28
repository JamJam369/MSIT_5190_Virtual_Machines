#!/usr/bin/env bash
set -euo pipefail

# =====================================================================
# Test 1: Baseline Overhead benchmark suite (bare metal vs KVM VM)
#
# Run interactively (answer the prompts, or press Enter for defaults):
#     ./run_bench.sh
# Run non-interactively (any value you set skips its prompt), e.g. only
# the network ping test with a 60 s cooldown:
#     TESTS=ping DURATION=20 COOLDOWN=60 RUNS=3 ./run_bench.sh
#
# Test choices: 1/cpu  2/memory  3/disk  4/ping  5/loopback  a/all
#   "all" = cpu, memory, disk, ping. Loopback (iperf3) is optional (5).
# Results are APPENDED to the CSV, so re-running a single test later and
# merging with earlier results just works.
# =====================================================================

# ================= CONFIGURATION =================
OUTPUT_CSV="${OUTPUT_CSV:-benchmark_results.csv}"
FIO_JOBS=4                       # fio --numjobs (logged as the thread count for disk rows)
# =================================================

TESTS="${TESTS:-}"
RUNS="${RUNS:-}"
THREADS="${THREADS:-}"
DURATION="${DURATION:-}"
COOLDOWN="${COOLDOWN:-}"
PING_TARGET="${PING_TARGET:-}"

# ---------- 1. Which tests to run ----------
if [ -z "$TESTS" ]; then
    echo "Which tests do you want to run?"
    echo "  1) CPU            (sysbench)"
    echo "  2) Memory         (sysbench)"
    echo "  3) Disk I/O       (fio)"
    echo "  4) Network ping   (round-trip latency to a real outside host)"
    echo "  5) Network loopback (iperf3 to 127.0.0.1 - kernel only, NOT network virtualization)"
    echo "  a) All of 1-4"
    read -rp "Enter choices, e.g. 4  or  1,3  or  a  [default: a]: " TESTS || true
fi

RUN_CPU=0; RUN_MEM=0; RUN_DISK=0; RUN_PING=0; RUN_LOOP=0
sel="${TESTS,,}"; sel="${sel// /}"
[ -z "$sel" ] && sel="a"
IFS=',' read -ra ITEMS <<< "$sel"
for it in "${ITEMS[@]}"; do
    case "$it" in
        a|all)               RUN_CPU=1; RUN_MEM=1; RUN_DISK=1; RUN_PING=1 ;;
        1|cpu)               RUN_CPU=1 ;;
        2|mem|memory)        RUN_MEM=1 ;;
        3|disk|io|fio)       RUN_DISK=1 ;;
        4|ping|net|network)  RUN_PING=1 ;;
        5|loop|loopback|iperf|iperf3) RUN_LOOP=1 ;;
        *) echo "Error: unknown test choice '$it'"; exit 1 ;;
    esac
done

# ---------- 2. Auto-install only what the chosen tests need ----------
NEED_PKGS=()
need() {  # need <command> <package>
    if ! command -v "$1" &>/dev/null; then NEED_PKGS+=("$2"); fi
}
if [ "$RUN_CPU" -eq 1 ] || [ "$RUN_MEM" -eq 1 ]; then need sysbench sysbench; fi
if [ "$RUN_DISK" -eq 1 ]; then need fio fio; fi
if [ "$RUN_LOOP" -eq 1 ]; then need iperf3 iperf3; fi
if [ "$RUN_PING" -eq 1 ]; then need ping iputils-ping; fi

if [ ${#NEED_PKGS[@]} -gt 0 ]; then
    echo "Missing required tools (packages): ${NEED_PKGS[*]}"
    echo "Installing missing packages automatically..."
    sudo apt update && sudo apt install -y "${NEED_PKGS[@]}"
    echo "Installation complete!"
    echo ""
fi

# ---------- 3. Interactive prompts (only the ones that apply) ----------
MAX_THREADS=$(nproc)
if [ -z "$THREADS" ]; then
    if [ "$RUN_CPU" -eq 1 ] || [ "$RUN_MEM" -eq 1 ] || [ "$RUN_LOOP" -eq 1 ]; then
        read -rp "Enter number of CPU threads to test [default: 6, max: ${MAX_THREADS}]: " THREADS || true
    fi
fi
THREADS="${THREADS:-6}"

if [ -z "$DURATION" ]; then read -rp "Enter test duration in seconds [default: 20]: " DURATION || true; fi
DURATION="${DURATION:-20}"

if [ -z "$RUNS" ]; then read -rp "Enter number of runs per test [default: 3]: " RUNS || true; fi
RUNS="${RUNS:-3}"

if [ -z "$COOLDOWN" ]; then read -rp "Enter cooldown time between runs in seconds [default: 60]: " COOLDOWN || true; fi
COOLDOWN="${COOLDOWN:-60}"

if [ "$RUN_PING" -eq 1 ] && [ -z "$PING_TARGET" ]; then
    echo "Ping target: use the SAME IP address on the host and in the VM."
    echo "(8.8.8.8 is Google's public DNS server. A hostname like google.com can resolve"
    echo " to a different address in each environment and skew the comparison.)"
    read -rp "Enter ping target [default: 8.8.8.8]: " PING_TARGET || true
fi
PING_TARGET="${PING_TARGET:-8.8.8.8}"

# Validate inputs
for val in "$THREADS" "$DURATION" "$RUNS"; do
    if ! [[ "$val" =~ ^[1-9][0-9]*$ ]]; then
        echo "Error: Threads, Duration, and Runs must be positive integers."
        exit 1
    fi
done
if ! [[ "$COOLDOWN" =~ ^[0-9]+$ ]]; then
    echo "Error: Cooldown must be 0 or a positive integer."
    exit 1
fi
if ! [[ "$PING_TARGET" =~ ^[A-Za-z0-9._:-]+$ ]]; then
    echo "Error: ping target contains unexpected characters."
    exit 1
fi

# ---------- 4. Environment detection (same labels as before) ----------
ENV_TYPE="bare-metal"
if systemd-detect-virt -q 2>/dev/null; then
    ENV_TYPE="kvm-vm-$(systemd-detect-virt)"
fi
HOSTNAME_STR=$(hostname)

# Helper function to read CPU temperature in Celsius
get_cpu_temp() {
    local temp_c="N/A"
    for zone in /sys/class/thermal/thermal_zone*; do
        if [ -r "$zone/type" ] && [ -r "$zone/temp" ]; then
            local ztype
            ztype=$(cat "$zone/type" 2>/dev/null || true)
            if [[ "$ztype" == *"pkg_temp"* || "$ztype" == *"Tctl"* || "$ztype" == *"acpitz"* ]]; then
                local raw
                raw=$(cat "$zone/temp" 2>/dev/null || echo "")
                if [[ "$raw" =~ ^[0-9]+$ ]] && [ "$raw" -gt 0 ]; then
                    temp_c=$(awk "BEGIN {printf \"%.1f\", $raw / 1000}")
                    break
                fi
            fi
        fi
    done

    if [ "$temp_c" == "N/A" ] && [ -r "/sys/class/thermal/thermal_zone0/temp" ]; then
        local raw
        raw=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null || echo "")
        if [[ "$raw" =~ ^[0-9]+$ ]] && [ "$raw" -gt 0 ]; then
            temp_c=$(awk "BEGIN {printf \"%.1f\", $raw / 1000}")
        fi
    fi

    echo "$temp_c"
}

# Create CSV header if file doesn't exist yet (same columns as before)
if [ ! -f "$OUTPUT_CSV" ]; then
    echo "Timestamp,Environment,Hostname,Test_Category,Metric_Name,Value,Unit,Run_Number,Threads,Duration_Sec,Cooldown_Sec,CPU_Temp_C" > "$OUTPUT_CSV"
fi

# log_metric <category> <metric> <value> <unit> <run> <temp> [threads]
log_metric() {
    local category="$1" metric="$2" value="$3" unit="$4" run="$5" temp="$6"
    local thr="${7:-$THREADS}"
    local ts
    ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    echo "${ts},${ENV_TYPE},${HOSTNAME_STR},${category},${metric},${value},${unit},${run},${thr},${DURATION},${COOLDOWN},${temp}" >> "$OUTPUT_CSV"
}

# Cool down BEFORE every run except the very first one, so runs and tests
# are always spaced out, with no wasted wait at the start or the end.
RAN_ANY=0
pre_run() {
    if [ "$RAN_ANY" -eq 1 ] && [ "$COOLDOWN" -gt 0 ]; then
        echo "Cooling down for ${COOLDOWN}s..."
        sleep "$COOLDOWN"
    fi
    RAN_ANY=1
}

SELECTED=""
[ "$RUN_CPU" -eq 1 ] && SELECTED+="cpu "
[ "$RUN_MEM" -eq 1 ] && SELECTED+="memory "
[ "$RUN_DISK" -eq 1 ] && SELECTED+="disk "
[ "$RUN_PING" -eq 1 ] && SELECTED+="ping "
[ "$RUN_LOOP" -eq 1 ] && SELECTED+="loopback "

echo "=========================================="
echo "Starting Benchmark Suite ($ENV_TYPE)"
echo "Tests: ${SELECTED}"
echo "Threads: $THREADS | Runs: $RUNS | Duration: ${DURATION}s | Cooldown: ${COOLDOWN}s"
echo "Current CPU Temp: $(get_cpu_temp) °C"
echo "Output:  $OUTPUT_CSV"
echo "=========================================="

# ---------- 5. TESTS ----------

# 1. CPU BENCHMARK (sysbench)
if [ "$RUN_CPU" -eq 1 ]; then
    for i in $(seq 1 "$RUNS"); do
        pre_run
        echo "[CPU] Run $i of $RUNS (${DURATION}s)..."
        OUT=$(sysbench cpu --cpu-max-prime=20000 --threads="$THREADS" --time="$DURATION" run)
        TEMP_NOW=$(get_cpu_temp)
        EPS=$(echo "$OUT" | awk '/events per second:/ {print $4}')
        LAT95=$(echo "$OUT" | awk '/95th percentile:/ {print $3}')
        log_metric "CPU" "Events_Per_Second" "$EPS" "events/sec" "$i" "$TEMP_NOW"
        log_metric "CPU" "Latency_95th_Pct" "$LAT95" "ms" "$i" "$TEMP_NOW"
    done
fi

# 2. MEMORY BENCHMARK (sysbench)
if [ "$RUN_MEM" -eq 1 ]; then
    for i in $(seq 1 "$RUNS"); do
        pre_run
        echo "[Memory] Run $i of $RUNS (${DURATION}s)..."
        OUT=$(sysbench memory --memory-block-size=1M --memory-total-size=500G --threads="$THREADS" --time="$DURATION" run)
        TEMP_NOW=$(get_cpu_temp)
        MIB_SEC=$(echo "$OUT" | awk -F'[()]' '/transferred/ {print $2}' | awk '{print $1}')
        log_metric "Memory" "Throughput" "$MIB_SEC" "MiB/sec" "$i" "$TEMP_NOW"
    done
fi

# 3. DISK I/O BENCHMARK (fio - 70/30 Random Read/Write, Direct I/O)
if [ "$RUN_DISK" -eq 1 ]; then
    for i in $(seq 1 "$RUNS"); do
        pre_run
        echo "[Disk I/O] Run $i of $RUNS (${DURATION}s)..."
        # grep keeps only the terse data line, in case fio prints any warnings first
        OUT=$(fio --name=randrw --ioengine=libaio --iodepth=32 --rw=randrw --rwmixread=70 --bs=4k --direct=1 --size=2G --numjobs="$FIO_JOBS" --runtime="$DURATION" --time_based --group_reporting --output-format=terse | grep -E '^[0-9]+;' | tail -n 1)
        TEMP_NOW=$(get_cpu_temp)
        READ_IOPS=$(echo "$OUT" | awk -F';' '{print $8}')
        WRITE_IOPS=$(echo "$OUT" | awk -F';' '{print $49}')
        READ_BW=$(echo "$OUT" | awk -F';' '{print $7}')
        WRITE_BW=$(echo "$OUT" | awk -F';' '{print $48}')
        log_metric "Disk_IO" "Read_IOPS" "$READ_IOPS" "IOPS" "$i" "$TEMP_NOW" "$FIO_JOBS"
        log_metric "Disk_IO" "Write_IOPS" "$WRITE_IOPS" "IOPS" "$i" "$TEMP_NOW" "$FIO_JOBS"
        log_metric "Disk_IO" "Read_Bandwidth" "$READ_BW" "KB/s" "$i" "$TEMP_NOW" "$FIO_JOBS"
        log_metric "Disk_IO" "Write_Bandwidth" "$WRITE_BW" "KB/s" "$i" "$TEMP_NOW" "$FIO_JOBS"
        rm -f randrw.*
    done
fi

# 4. NETWORK PING (round-trip latency to a real outside host)
#    Bare metal: laptop NIC -> router -> internet.
#    VM:         virtual NIC -> virtual switch/bridge -> host -> laptop NIC -> router -> internet.
#    Same destination, so any gap is mostly the extra virtual hops (plus noise).
if [ "$RUN_PING" -eq 1 ]; then
    PING_COUNT=$(( DURATION * 5 ))   # 5 pings/sec (0.2 s is the fastest non-root interval)
    PROBE=$(LC_ALL=C ping -n -c 3 -W 2 "$PING_TARGET" 2>&1 || true)
    RESOLVED=$(echo "$PROBE" | sed -nE 's/^PING [^ ]+ \(([^)]+)\).*/\1/p' | head -n 1 || true)
    if ! echo "$PROBE" | grep -q ' bytes from '; then
        echo "Warning: no reply from $PING_TARGET (no network, or ICMP blocked). Skipping ping test."
        echo "         In a KVM VM, check that the VM's network is up (e.g. 'ip addr', default NAT network)."
    else
        echo "Ping target: $PING_TARGET (resolves to ${RESOLVED:-$PING_TARGET})"
        echo "Network path: $(ip route get "${RESOLVED:-$PING_TARGET}" 2>/dev/null | head -n 1 || echo 'unknown')"
        for i in $(seq 1 "$RUNS"); do
            pre_run
            echo "[Network Ping] Run $i of $RUNS ($PING_COUNT pings over ~${DURATION}s)..."
            OUT=$(LC_ALL=C ping -n -c "$PING_COUNT" -i 0.2 -W 2 "$PING_TARGET" 2>&1 || true)
            TEMP_NOW=$(get_cpu_temp)
            # one RTT per line, sorted ascending
            TIMES=$(echo "$OUT" | grep -oE 'time=[0-9.]+' | cut -d= -f2 | sort -n || true)
            STATS=$(printf '%s\n' "$TIMES" | awk '
                NF { a[++n]=$1+0; s+=$1; ss+=$1*$1 }
                END {
                    if (n==0) { print "N/A N/A N/A N/A N/A N/A 0"; exit }
                    mean=s/n; var=ss/n-mean*mean; if (var<0) var=0; sd=sqrt(var)
                    med=(n%2)? a[(n+1)/2] : (a[n/2]+a[n/2+1])/2
                    idx=int(0.95*n); if (idx<0.95*n) idx++; if (idx<1) idx=1
                    printf "%.3f %.3f %.3f %.3f %.3f %.3f %d", a[1], mean, med, a[idx], a[n], sd, n
                }')
            read -r P_MIN P_AVG P_MED P_P95 P_MAX P_SD P_N <<< "$STATS"
            P_LOSS=$(echo "$OUT" | grep -oE '[0-9.]+% packet loss' | grep -oE '^[0-9.]+' || true)
            P_LOSS="${P_LOSS:-N/A}"
            log_metric "Network_Ping" "RTT_Median" "$P_MED" "ms" "$i" "$TEMP_NOW" 1
            log_metric "Network_Ping" "RTT_Min" "$P_MIN" "ms" "$i" "$TEMP_NOW" 1
            log_metric "Network_Ping" "RTT_Average" "$P_AVG" "ms" "$i" "$TEMP_NOW" 1
            log_metric "Network_Ping" "RTT_95th_Pct" "$P_P95" "ms" "$i" "$TEMP_NOW" 1
            log_metric "Network_Ping" "RTT_Max" "$P_MAX" "ms" "$i" "$TEMP_NOW" 1
            log_metric "Network_Ping" "Jitter_StdDev" "$P_SD" "ms" "$i" "$TEMP_NOW" 1
            log_metric "Network_Ping" "Packet_Loss" "$P_LOSS" "percent" "$i" "$TEMP_NOW" 1
            log_metric "Network_Ping" "Replies_Received" "$P_N" "count" "$i" "$TEMP_NOW" 1
            echo "    median ${P_MED} ms | min ${P_MIN} ms | p95 ${P_P95} ms | loss ${P_LOSS}% | replies ${P_N}"
        done
    fi
fi

# 5. NETWORK LOOPBACK BENCHMARK (iperf3) - optional, kept for comparison with earlier data.
#    NOTE: this never touches a virtual NIC or switch, so it does NOT measure network virtualization.
if [ "$RUN_LOOP" -eq 1 ]; then
    for i in $(seq 1 "$RUNS"); do
        pre_run
        echo "[Network Loopback] Run $i of $RUNS (${DURATION}s)..."
        iperf3 -s -D -p 5201 >/dev/null 2>&1
        sleep 1
        OUT=$(iperf3 -c 127.0.0.1 -p 5201 -P "$THREADS" -t "$DURATION" -f m)
        TEMP_NOW=$(get_cpu_temp)
        pkill -f "iperf3 -s -D -p 5201" || true
        # [SUM] line exists only with 2+ streams; fall back to the single-stream receiver line
        MBPS=$(echo "$OUT" | awk '/\[SUM\].*receiver/ {print $(NF-2)}')
        if [ -z "$MBPS" ]; then
            MBPS=$(echo "$OUT" | awk '/receiver/ {print $(NF-2)}' | tail -n 1)
        fi
        log_metric "Network_Loopback" "Throughput" "$MBPS" "Mbits/sec" "$i" "$TEMP_NOW"
    done
fi

echo "=========================================="
echo "Done! Results saved to $OUTPUT_CSV"
echo "=========================================="

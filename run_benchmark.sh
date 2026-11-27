#!/usr/bin/env bash
set -euo pipefail

# ================= CONFIGURATION =================
RUNS=3
OUTPUT_CSV="benchmark_results.csv"
REQUIRED_PKGS=(sysbench fio iperf3)
# =================================================

# 0. Auto-install missing benchmark packages if needed
MISSING_PKGS=()
for pkg in "${REQUIRED_PKGS[@]}"; do
    if ! command -v "$pkg" &>/dev/null; then
        MISSING_PKGS+=("$pkg")
    fi
done

if [ ${#MISSING_PKGS[@]} -gt 0 ]; then
    echo "Missing required tools: ${MISSING_PKGS[*]}"
    echo "Installing missing packages automatically..."
    sudo apt update && sudo apt install -y "${MISSING_PKGS[@]}"
    echo "Installation complete!"
    echo ""
fi

# 1. Interactive Prompts (press Enter to accept defaults)
MAX_THREADS=$(nproc)
read -rp "Enter number of CPU threads to test [default: 6, max: ${MAX_THREADS}]: " INPUT_THREADS
THREADS="${INPUT_THREADS:-6}"

read -rp "Enter test duration in seconds [default: 20]: " INPUT_DURATION
DURATION="${INPUT_DURATION:-20}"

read -rp "Enter cooldown time between runs in seconds [default: 20]: " INPUT_COOLDOWN
COOLDOWN="${INPUT_COOLDOWN:-20}"

# Validate positive integer inputs
for val in "$THREADS" "$DURATION"; do
    if ! [[ "$val" =~ ^[1-9][0-9]*$ ]]; then
        echo "Error: Threads and Duration must be positive integers."
        exit 1
    fi
done

if ! [[ "$COOLDOWN" =~ ^[0-9]+$ ]]; then
    echo "Error: Cooldown must be 0 or a positive integer."
    exit 1
fi

# Detect whether running on bare metal or inside a VM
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

# Create CSV header if file doesn't exist yet
if [ ! -f "$OUTPUT_CSV" ]; then
    echo "Timestamp,Environment,Hostname,Test_Category,Metric_Name,Value,Unit,Run_Number,Threads,Duration_Sec,Cooldown_Sec,CPU_Temp_C" > "$OUTPUT_CSV"
fi

log_metric() {
    local category="$1"
    local metric="$2"
    local value="$3"
    local unit="$4"
    local run="$5"
    local temp="$6"
    local ts
    ts=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    echo "${ts},${ENV_TYPE},${HOSTNAME_STR},${category},${metric},${value},${unit},${run},${THREADS},${DURATION},${COOLDOWN},${temp}" >> "$OUTPUT_CSV"
}

cooldown() {
    if [ "$COOLDOWN" -gt 0 ]; then
        echo "Cooling down for ${COOLDOWN}s..."
        sleep "$COOLDOWN"
    fi
}

echo "=========================================="
echo "Starting Benchmark Suite ($ENV_TYPE)"
echo "Threads: $THREADS | Runs: $RUNS | Duration: ${DURATION}s | Cooldown: ${COOLDOWN}s"
echo "Current CPU Temp: $(get_cpu_temp) °C"
echo "Output:  $OUTPUT_CSV"
echo "=========================================="

# 1. CPU BENCHMARK (sysbench)
for i in $(seq 1 $RUNS); do
    echo "[CPU] Run $i of $RUNS (${DURATION}s)..."
    OUT=$(sysbench cpu --cpu-max-prime=20000 --threads="$THREADS" --time="$DURATION" run)
    TEMP_NOW=$(get_cpu_temp)
    EPS=$(echo "$OUT" | awk '/events per second:/ {print $4}')
    LAT95=$(echo "$OUT" | awk '/95th percentile:/ {print $3}')
    log_metric "CPU" "Events_Per_Second" "$EPS" "events/sec" "$i" "$TEMP_NOW"
    log_metric "CPU" "Latency_95th_Pct" "$LAT95" "ms" "$i" "$TEMP_NOW"
    cooldown
done

# 2. MEMORY BENCHMARK (sysbench)
for i in $(seq 1 $RUNS); do
    echo "[Memory] Run $i of $RUNS (${DURATION}s)..."
    OUT=$(sysbench memory --memory-block-size=1M --memory-total-size=500G --threads="$THREADS" --time="$DURATION" run)
    TEMP_NOW=$(get_cpu_temp)
    MIB_SEC=$(echo "$OUT" | awk -F'[()]' '/transferred/ {print $2}' | awk '{print $1}')
    log_metric "Memory" "Throughput" "$MIB_SEC" "MiB/sec" "$i" "$TEMP_NOW"
    cooldown
done

# 3. DISK I/O BENCHMARK (fio - 70/30 Random Read/Write, Direct I/O)
for i in $(seq 1 $RUNS); do
    echo "[Disk I/O] Run $i of $RUNS (${DURATION}s)..."
    OUT=$(fio --name=randrw --ioengine=libaio --iodepth=32 --rw=randrw --rwmixread=70 --bs=4k --direct=1 --size=2G --numjobs=4 --runtime="$DURATION" --time_based --group_reporting --output-format=terse)
    TEMP_NOW=$(get_cpu_temp)
    READ_IOPS=$(echo "$OUT" | awk -F';' '{print $8}')
    WRITE_IOPS=$(echo "$OUT" | awk -F';' '{print $49}')
    READ_BW=$(echo "$OUT" | awk -F';' '{print $7}')
    WRITE_BW=$(echo "$OUT" | awk -F';' '{print $48}')
    log_metric "Disk_IO" "Read_IOPS" "$READ_IOPS" "IOPS" "$i" "$TEMP_NOW"
    log_metric "Disk_IO" "Write_IOPS" "$WRITE_IOPS" "IOPS" "$i" "$TEMP_NOW"
    log_metric "Disk_IO" "Read_Bandwidth" "$READ_BW" "KB/s" "$i" "$TEMP_NOW"
    log_metric "Disk_IO" "Write_Bandwidth" "$WRITE_BW" "KB/s" "$i" "$TEMP_NOW"
    rm -f randrw.*
    cooldown
done

# 4. NETWORK LOOPBACK BENCHMARK (iperf3)
for i in $(seq 1 $RUNS); do
    echo "[Network Loopback] Run $i of $RUNS (${DURATION}s)..."
    iperf3 -s -D -p 5201 >/dev/null 2>&1
    sleep 1
    OUT=$(iperf3 -c 127.0.0.1 -p 5201 -P "$THREADS" -t "$DURATION" -f m)
    TEMP_NOW=$(get_cpu_temp)
    pkill -f "iperf3 -s -D -p 5201" || true
    MBPS=$(echo "$OUT" | awk '/\[SUM\].*receiver/ {print $(NF-2)}')
    log_metric "Network_Loopback" "Throughput" "$MBPS" "Mbits/sec" "$i" "$TEMP_NOW"
    if [ "$i" -lt "$RUNS" ]; then
        cooldown
    fi
done

echo "=========================================="
echo "Done! Results saved to $OUTPUT_CSV"
echo "=========================================="

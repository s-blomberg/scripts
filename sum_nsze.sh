### Script - Calculating Total Namespaces LBA
### Get size of all NVMe name spaces, combine to total LBA

### sudo ./sum_nsze.sh /dev/nvme0
### chmod +x sum_nsze.sh to add execution privileges

#!/usr/bin/env bash
set -euo pipefail

# Usage: ./sum_nsze.sh /dev/nvme0
# Default controller: /dev/nvme0 if none passed

ctrl=${1:-/dev/nvme0}

echo "Using controller: $ctrl"
echo "Collecting namespaces from nvme list-ns ..."

# Get raw output once
raw_output=$(sudo nvme list-ns "$ctrl" -a 2>/dev/null || true)
printf '%s\n' "$raw_output"

# Parse nsids from possible formats:
#   1
#   nsid: 1
#   [   0]:0x1  (your case)
mapfile -t nsids < <(
  printf '%s\n' "$raw_output" | awk '
    # case 1: plain decimal line like "1"
    /^[0-9]+$/ { print $1; next }

    # case 2: verbose "nsid: 1"
    $1 == "nsid:" && $2 ~ /^[0-9]+$/ { print $2; next }

    # case 3: "[   0]:0x1" style -> extract the 0x... part
    /^\[/ {
        if (match($0, /0x[0-9A-Fa-f]+/)) {
            print substr($0, RSTART, RLENGTH)
        }
        next
    }
  '
)

if [[ ${#nsids[@]} -eq 0 ]]; then
    echo
    echo "!!! No namespaces parsed from nvme list-ns output."
    echo "Check the above raw output; parser may need tweaking for this system."
    exit 1
fi

echo
echo "Parsed namespace IDs (raw): ${nsids[*]}"

total=0

for raw_nsid in "${nsids[@]}"; do
    # Convert nsid to decimal (handles 0x1 style)
    if [[ $raw_nsid == 0x* || $raw_nsid == 0X* ]]; then
        nsid=$((16#${raw_nsid#0x}))
    else
        nsid=$raw_nsid
    fi

    echo
    echo "Processing namespace: raw_nsid=$raw_nsid  ->  nsid=$nsid"

    # Get nsze (may be decimal or 0xHEX)
    raw_nsze=$(sudo nvme id-ns "$ctrl" -n "$nsid" | awk '/nsze/ {print $3}')

    if [[ $raw_nsze == 0x* || $raw_nsze == 0X* ]]; then
        nsze=$((16#${raw_nsze#0x}))
    else
        nsze=$raw_nsze
    fi

    echo "  nsze=$nsze"
    total=$(( total + nsze ))
done

echo
echo "Total nsze across all namespaces on $ctrl = $total (LBAs)"
echo
echo "Example create-ns command:"
echo "  sudo nvme create-ns $ctrl -s $total -c $total -f 0"

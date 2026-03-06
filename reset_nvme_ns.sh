#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<EOF
Usage: sudo $0 [options]

Options:
  -d, --device <ctrl>   NVMe controller device (default: /dev/nvme0)
  -y, --yes             Skip confirmations
  -h, --help            Show this help

Examples:
  sudo $0 -d /dev/nvme0
  sudo $0 -d /dev/nvme0 -y
EOF
}

ctrl="/dev/nvme0"
force=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -d|--device)
      ctrl="$2"
      shift 2
      ;;
    -y|--yes)
      force=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1"
      usage
      exit 1
      ;;
  esac
done

if [[ ! -e "$ctrl" ]]; then
  echo "ERROR: Controller $ctrl does not exist."
  exit 1
fi

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "ERROR: Required command not found: $1"
    exit 1
  }
}

require_cmd nvme
require_cmd awk
require_cmd grep
require_cmd sed

echo "Using controller: $ctrl"
echo

# -----------------------------
# Helpers
# -----------------------------

to_dec() {
  local v="$1"
  if [[ "$v" == 0x* || "$v" == 0X* ]]; then
    printf '%u\n' "$((16#${v#0x}))"
  else
    printf '%u\n' "$v"
  fi
}

confirm_yes() {
  local prompt="$1"
  if [[ $force -eq 1 ]]; then
    echo "--yes specified, skipping prompt: $prompt"
    return 0
  fi
  read -rp "$prompt " ans
  [[ "$ans" == "YES" ]]
}

parse_nsids() {
  awk '
    /^[0-9]+$/ { print $1; next }
    $1 == "nsid:" && $2 ~ /^[0-9]+$/ { print $2; next }
    /^\[/ {
      if (match($0, /0x[0-9A-Fa-f]+/)) {
        print substr($0, RSTART, RLENGTH)
      }
      next
    }
  '
}

get_cntlid() {
  local out raw
  out="$(sudo nvme id-ctrl "$ctrl" 2>/dev/null || true)"
  raw="$(printf '%s\n' "$out" | awk '
    /^[[:space:]]*cntlid[[:space:]]*:/ {
      print $3
      exit
    }'
  )"

  if [[ -z "${raw:-}" ]]; then
    echo "ERROR: Could not determine cntlid from nvme id-ctrl $ctrl"
    exit 1
  fi

  to_dec "$raw"
}

get_unvmcap_bytes() {
  local out raw
  out="$(sudo nvme id-ctrl "$ctrl" -H 2>/dev/null || sudo nvme id-ctrl "$ctrl" 2>/dev/null || true)"

  raw="$(printf '%s\n' "$out" | awk '
    BEGIN { IGNORECASE=1 }
    /^[[:space:]]*unvmcap[[:space:]]*:/ {
      gsub(/,/, "", $3)
      print $3
      exit
    }'
  )"

  if [[ -z "${raw:-}" ]]; then
    echo "ERROR: Could not parse unvmcap from nvme id-ctrl output."
    exit 1
  fi

  printf '%s\n' "$raw"
}

# Parse supported LBA formats from id-ns output of an existing namespace.
# Outputs lines like: "0 9 512" meaning format_index=0, lbads=9, lba_bytes=512
get_lba_formats() {
  local nsid="$1"
  sudo nvme id-ns "$ctrl" -n "$nsid" 2>/dev/null | awk '
    /^[[:space:]]*lbaf[[:space:]]+[0-9]+[[:space:]]*:/ {
      idx = $2
      sub(/:/, "", idx)

      lbads = ""
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^lbads:/) {
          split($i, a, ":")
          lbads = a[2]
        }
      }

      if (lbads ~ /^[0-9]+$/) {
        bytes = 2 ^ lbads
        printf "%s %s %.0f\n", idx, lbads, bytes
      }
    }'
}

pick_format_for_sector_size() {
  local nsid="$1"
  local wanted_bytes="$2"
  local formats chosen=""

  formats="$(get_lba_formats "$nsid")"
  if [[ -z "${formats:-}" ]]; then
    echo "ERROR: Could not parse LBA formats from namespace $nsid"
    exit 1
  fi

  echo "Supported LBA formats discovered from namespace $nsid:"
  printf '%s\n' "$formats" | awk '{ printf "  format_index=%s  lbads=%s  lba_bytes=%s\n", $1, $2, $3 }'
  echo

  chosen="$(printf '%s\n' "$formats" | awk -v want="$wanted_bytes" '$3 == want { print $1; exit }')"
  if [[ -z "${chosen:-}" ]]; then
    echo "ERROR: This drive does not appear to advertise an LBA format for ${wanted_bytes}-byte sectors."
    exit 1
  fi

  printf '%s\n' "$chosen"
}

prompt_sector_size() {
  local choice
  if [[ $force -eq 1 ]]; then
    echo "512"
    return 0
  fi

  echo "Choose target sector size for the new full-capacity namespace:"
  echo "  1) 512-byte"
  echo "  2) 4096-byte (4k)"
  read -rp "Enter 1 or 2: " choice

  case "$choice" in
    1) echo "512" ;;
    2) echo "4096" ;;
    *)
      echo "ERROR: Invalid choice."
      exit 1
      ;;
  esac
}

# -----------------------------
# Step 1: list namespaces
# -----------------------------

echo "--- Step 1: Collecting existing namespaces ---"
raw_ns_output="$(sudo nvme list-ns "$ctrl" -a 2>/dev/null || true)"
printf '%s\n' "$raw_ns_output"
echo

mapfile -t raw_nsids < <(printf '%s\n' "$raw_ns_output" | parse_nsids)

if [[ ${#raw_nsids[@]} -eq 0 ]]; then
  echo "No namespaces found on $ctrl."
  echo "Nothing to delete. Exiting."
  exit 1
fi

declare -a nsids=()
for raw in "${raw_nsids[@]}"; do
  nsids+=( "$(to_dec "$raw")" )
done

echo "Parsed namespace IDs: ${nsids[*]}"
echo

first_nsid="${nsids[0]}"

# -----------------------------
# Step 2: choose desired sector size
# -----------------------------

echo "--- Step 2: Choose desired target sector size ---"
sector_bytes="$(prompt_sector_size)"
format_idx="$(pick_format_for_sector_size "$first_nsid" "$sector_bytes")"
echo "Selected sector size: ${sector_bytes} bytes"
echo "Selected format index: $format_idx"
echo

# -----------------------------
# Step 3: confirmation before deletion
# -----------------------------

echo "--- Step 3: Confirmation ---"
echo "This will DELETE the following namespaces on $ctrl:"
for nsid in "${nsids[@]}"; do
  echo "  nsid=$nsid"
done
echo
echo "After deletion, the script will:"
echo "  - read UNVMCAP"
echo "  - calculate maximum full-drive namespace size"
echo "  - create one namespace using ${sector_bytes}-byte sectors"
echo "  - attach it to the real controller ID"
echo "  - reset the controller"
echo

if ! confirm_yes "Type EXACTLY 'YES' to continue with namespace deletion:"; then
  echo "Aborted by user."
  exit 1
fi
echo

# -----------------------------
# Step 4: detach namespaces (best effort)
# -----------------------------

echo "--- Step 4: Detaching existing namespaces (best effort) ---"
cntlid="$(get_cntlid)"
echo "Detected controller ID: $cntlid"
echo

set +e
for nsid in "${nsids[@]}"; do
  echo "Detaching nsid=$nsid from cntlid=$cntlid ..."
  sudo nvme detach-ns "$ctrl" -n "$nsid" -c "$cntlid" >/dev/null 2>&1 || true
done
set -e
echo

# -----------------------------
# Step 5: delete namespaces one by one
# -----------------------------

echo "--- Step 5: Deleting namespaces one by one ---"
for nsid in "${nsids[@]}"; do
  echo "Deleting namespace nsid=$nsid ..."
  sudo nvme delete-ns "$ctrl" -n "$nsid"
done
echo

# -----------------------------
# Step 6: verify empty
# -----------------------------

echo "--- Step 6: Verifying no namespaces remain ---"
post_delete="$(sudo nvme list-ns "$ctrl" -a 2>/dev/null || true)"
printf '%s\n' "$post_delete"
echo

mapfile -t remaining_nsids < <(printf '%s\n' "$post_delete" | parse_nsids)
if [[ ${#remaining_nsids[@]} -gt 0 ]]; then
  echo "ERROR: Namespaces still remain after deletion: ${remaining_nsids[*]}"
  exit 1
fi

echo "No remaining namespaces detected."
echo

# -----------------------------
# Step 7: query full unallocated capacity
# -----------------------------

echo "--- Step 7: Querying full unallocated capacity ---"
unvmcap_bytes="$(get_unvmcap_bytes)"
echo "UNVMCAP bytes: $unvmcap_bytes"

if ! [[ "$unvmcap_bytes" =~ ^[0-9]+$ ]]; then
  echo "ERROR: Parsed UNVMCAP is not numeric."
  exit 1
fi

nsze="$(( unvmcap_bytes / sector_bytes ))"
remainder="$(( unvmcap_bytes % sector_bytes ))"

echo "Chosen sector size: $sector_bytes bytes"
echo "Calculated full-capacity namespace size:"
echo "  nsze = $nsze LBAs"
echo "  ncap = $nsze LBAs"

if [[ "$remainder" -ne 0 ]]; then
  echo "WARNING: UNVMCAP is not evenly divisible by $sector_bytes."
  echo "The script will round down by $remainder bytes."
fi
echo

if ! confirm_yes "Type EXACTLY 'YES' to create the new full-capacity namespace:"; then
  echo "Aborted by user."
  exit 1
fi
echo

# -----------------------------
# Step 8: create namespace
# -----------------------------

echo "--- Step 8: Creating one full-capacity namespace ---"
create_out="$(sudo nvme create-ns "$ctrl" -s "$nsze" -c "$nsze" -f "$format_idx")"
printf '%s\n' "$create_out"
echo

new_nsid="$(printf '%s\n' "$create_out" | awk '
  {
    if ($0 ~ /nsid:[0-9]+/) {
      line = $0
      sub(/.*nsid:/, "", line)
      sub(/[^0-9].*$/, "", line)
      print line
      exit
    }
  }'
)"

if [[ -z "${new_nsid:-}" ]]; then
  echo "ERROR: Could not parse new namespace ID from create-ns output."
  exit 1
fi

echo "Created new namespace: nsid=$new_nsid"
echo

# -----------------------------
# Step 9: attach new namespace
# -----------------------------

echo "--- Step 9: Attaching new namespace to controller ---"
cntlid="$(get_cntlid)"
echo "Using controller ID: $cntlid"
sudo nvme attach-ns "$ctrl" -n "$new_nsid" -c "$cntlid"
echo

# -----------------------------
# Step 10: reset controller
# -----------------------------

echo "--- Step 10: Resetting controller ---"
sudo nvme reset "$ctrl"
echo

# -----------------------------
# Step 11: final verification
# -----------------------------

echo "--- Step 11: Final NVMe device list ---"
sudo nvme list
echo

echo "--- Done ---"
echo "Summary:"
echo "  Controller : $ctrl"
echo "  New nsid   : $new_nsid"
echo "  cntlid     : $cntlid"
echo "  Sector size: $sector_bytes bytes"
echo "  Format idx : $format_idx"
echo "  NSZE/NCAP  : $nsze LBAs"

#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORKSPACE="${GITHUB_WORKSPACE:-${REPO_ROOT}/work}"
OUT_DIR="${OUT_DIR:-/home/runner/out}"
REPORT_DIR="${WORKSPACE}/build-reports"

mkdir -p "${REPORT_DIR}"

SYMVERS=""
for cand in "${OUT_DIR}/common/Module.symvers" "${OUT_DIR}/dist/Module.symvers"; do
  if [ -s "${cand}" ]; then
    SYMVERS="${cand}"
    break
  fi
done

if [ -z "${SYMVERS}" ]; then
  echo "ERROR: Module.symvers not found under ${OUT_DIR}; cannot verify GKI ABI." >&2
  exit 1
fi

XML="$(find -L "${WORKSPACE}/kernel/common" "${OUT_DIR}" -maxdepth 5 \
  -name 'abi_gki_aarch64.xml' -type f -size +0 2>/dev/null | head -n1 || true)"

if [ -z "${XML}" ]; then
  echo "::warning title=ABI gate::abi_gki_aarch64.xml not found in kernel tree; ABI unverified"
  cat > "${REPORT_DIR}/abi-gate.txt" <<EOF
ABI gate: UNVERIFIED (abi_gki_aarch64.xml absent in this branch)
EOF
  exit 0
fi

echo "[*] ABI gate: comparing ${SYMVERS} against ${XML}"

awk -F'\t' 'NF>=2 && $1 ~ /^0x/ {print $2 "\t" $1}' "${SYMVERS}" \
  | perl -F'\t' -lane 'printf "%s\t0x%08x\n", $F[0], hex($F[1]) if @F >= 2' \
  | LC_ALL=C sort -u > /tmp/abi_ours.tsv

perl -ne '
  if (/<elf-symbol\b([^>]*)>/) {
    $a = $1;
    ($n) = $a =~ /name=.([^\x27"]+)./;
    ($c) = $a =~ /crc=.([^\x27"]+)./;
    printf "%s\t0x%08x\n", $n, hex($c) if defined $n && defined $c;
  }
' "${XML}" | LC_ALL=C sort -u > /tmp/abi_stock.tsv

LC_ALL=C join -t $'\t' -1 1 -2 1 /tmp/abi_ours.tsv /tmp/abi_stock.tsv > /tmp/abi_joined.tsv
COMPARED="$(wc -l < /tmp/abi_joined.tsv)"
awk -F'\t' '$2 != $3' /tmp/abi_joined.tsv > /tmp/abi_drift.tsv || true
DRIFTED="$(wc -l < /tmp/abi_drift.tsv)"

{
  echo "GKI ABI Gate Report (android12-5.10 / NX709J)"
  echo "Symvers: ${SYMVERS}"
  echo "Stock:   ${XML}"
  echo "Symbols compared: ${COMPARED}"
  echo "Symbols drifted:  ${DRIFTED}"
  if [ "${DRIFTED}" -gt 0 ]; then
    echo ""
    echo "Drifting symbols:"
    awk -F'\t' '{printf "  %s  ours=%s stock=%s\n", $1, $2, $3}' /tmp/abi_drift.tsv
  fi
} > "${REPORT_DIR}/abi-gate.txt"

if [ "${DRIFTED}" -gt 0 ]; then
  echo "ERROR: ${DRIFTED} GKI symbol CRC(s) drifted from stock ABI (would break vendor Wi-Fi/camera/fan modules):" >&2
  head -n 40 "${REPORT_DIR}/abi-gate.txt" >&2
  exit 1
fi

echo "[+] ABI gate PASSED: ${COMPARED} symbols verified against stock android12-5.10 KMI, 0 drift."

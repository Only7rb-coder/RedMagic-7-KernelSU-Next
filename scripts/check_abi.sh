#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
WORKSPACE="${GITHUB_WORKSPACE:-${REPO_ROOT}/work}"
OUT_DIR="${OUT_DIR:-/home/runner/out}"
REPORT_DIR="${WORKSPACE}/build-reports"

mkdir -p "${REPORT_DIR}"

TMP_ABI="$(mktemp -d)"
trap 'rm -rf "${TMP_ABI}"' EXIT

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
  echo "ERROR: android/abi_gki_aarch64.xml not found in kernel tree; refusing to ship unverified GKI ABI." >&2
  cat > "${REPORT_DIR}/abi-gate.txt" <<EOF
GKI ABI Gate Report (android12-5.10 / NX709J / NX679J)
Status: FAILED (abi_gki_aarch64.xml missing)
EOF
  exit 1
fi

echo "[*] ABI gate: comparing ${SYMVERS} against ${XML}"

awk -F'\t' 'NF>=2 && $1 ~ /^0x/ {print $2 "\t" $1}' "${SYMVERS}" \
  | perl -F'\t' -lane 'printf "%s\t0x%08x\n", $F[0], hex($F[1]) if @F >= 2' \
  | LC_ALL=C sort -u > "${TMP_ABI}/ours.tsv"

perl -ne '
  if (/<elf-symbol\b([^>]*)>/) {
    $a = $1;
    ($n) = $a =~ /name=.([^\x27"]+)./;
    ($c) = $a =~ /crc=.([^\x27"]+)./;
    printf "%s\t0x%08x\n", $n, hex($c) if defined $n && defined $c;
  }
' "${XML}" | LC_ALL=C sort -u > "${TMP_ABI}/stock.tsv"

STOCK_COUNT="$(wc -l < "${TMP_ABI}/stock.tsv")"
OURS_COUNT="$(wc -l < "${TMP_ABI}/ours.tsv")"

if [ "${STOCK_COUNT}" -eq 0 ] || [ "${OURS_COUNT}" -eq 0 ]; then
  echo "ERROR: Empty symbol table (stock=${STOCK_COUNT}, ours=${OURS_COUNT}); ABI gate cannot pass." >&2
  exit 1
fi

LC_ALL=C join -t $'\t' -1 1 -2 1 "${TMP_ABI}/ours.tsv" "${TMP_ABI}/stock.tsv" > "${TMP_ABI}/joined.tsv"
COMPARED="$(wc -l < "${TMP_ABI}/joined.tsv")"

cut -f1 "${TMP_ABI}/stock.tsv" | LC_ALL=C sort -u > "${TMP_ABI}/stock_names.txt"
cut -f1 "${TMP_ABI}/ours.tsv" | LC_ALL=C sort -u > "${TMP_ABI}/ours_names.txt"
LC_ALL=C comm -23 "${TMP_ABI}/stock_names.txt" "${TMP_ABI}/ours_names.txt" > "${TMP_ABI}/missing.txt"
MISSING="$(wc -l < "${TMP_ABI}/missing.txt")"

awk -F'\t' '$2 != $3' "${TMP_ABI}/joined.tsv" > "${TMP_ABI}/drift.tsv" || true
DRIFTED="$(wc -l < "${TMP_ABI}/drift.tsv")"

{
  echo "GKI ABI Gate Report (android12-5.10 / NX709J / NX679J)"
  echo "Symvers: ${SYMVERS}"
  echo "Stock:   ${XML}"
  echo "Stock KMI symbols: ${STOCK_COUNT}"
  echo "Symbols compared:  ${COMPARED}"
  echo "Symbols missing:   ${MISSING}"
  echo "Symbols drifted:   ${DRIFTED}"
  if [ "${MISSING}" -gt 0 ]; then
    echo ""
    echo "Missing stock GKI symbols:"
    sed 's/^/  /' "${TMP_ABI}/missing.txt"
  fi
  if [ "${DRIFTED}" -gt 0 ]; then
    echo ""
    echo "Drifting symbols:"
    awk -F'\t' '{printf "  %s  ours=%s stock=%s\n", $1, $2, $3}' "${TMP_ABI}/drift.tsv"
  fi
} > "${REPORT_DIR}/abi-gate.txt"

if [ "${COMPARED}" -eq 0 ] || [ "${MISSING}" -gt 0 ] || [ "${DRIFTED}" -gt 0 ]; then
  echo "ERROR: GKI ABI gate FAILED (compared=${COMPARED}/${STOCK_COUNT}, missing=${MISSING}, drifted=${DRIFTED}) — would break stock Nubia vendor_boot/vendor_dlkm modules:" >&2
  head -n 50 "${REPORT_DIR}/abi-gate.txt" >&2
  exit 1
fi

echo "[+] ABI gate PASSED: ${COMPARED}/${STOCK_COUNT} symbols verified against stock android12-5.10 KMI (0 missing, 0 drift)."

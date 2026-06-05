#!/usr/bin/env bash
#
# tools/qemu/reaper-repro-loop.sh — hunt the intermittent post-reap
# scheduler freeze (sched/reaper "stuck and frozen" after ~43 reaps).
#
# Runs headless SMP boots in a loop with the reaper-UAF instrumentation
# (branch debug/reaper-instrumentation) in place. That instrumentation
# turns the previously-silent freeze into a NAMED panic at the exact
# frame, via:
#   * an extended reaper reachability guard (now also checks the wait
#     queue, the sleep queue, and the per-CPU deferred-zombie slots), and
#   * a freed-task (0xDE poison) detector in RunqueuePushOn + Schedule().
# When any of those fire, this loop stops and keeps the offending log so
# the holder named in the panic identifies the root cause.
#
# The freeze is timing/SMP dependent — it did not reproduce in a single
# boot. Defaults below favour reproduction: 8 vCPUs (more race pressure)
# and a long per-boot timeout so the guest runs PAST the ~43rd reap
# (~t=22000ms guest time; a 25s wall-clock boot only reached ~8400ms).
#
# Usage:
#   tools/qemu/reaper-repro-loop.sh [iterations]      # default 50
# Env:
#   DUETOS_SMP       -smp value (default 8 — flat 8 vCPU)
#   DUETOS_TIMEOUT   per-boot wall-clock seconds (default 90)
#   REAPER_KEEP_ALL  =1 to keep every boot log, not just the hit
#
# Quick analysis of a kept log:
#   grep -an -e "REACHABLE TASK" -e "freed (reaped)" -e PANIC build/reaper-repro/boot-*.log

set -u

ITERS="${1:-50}"
export DUETOS_SMP="${DUETOS_SMP:-8}"
export DUETOS_TIMEOUT="${DUETOS_TIMEOUT:-90}"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/../.." && pwd)"
OUT_DIR="${REPO_ROOT}/build/reaper-repro"
mkdir -p "${OUT_DIR}"

# Fail fast if the kernel ISO isn't where run.sh expects. The usual cause
# is running from the /mnt/c Windows clone (which has no build/ — the
# build lives in the WSL clone, e.g. ~/DuetOS), or simply not having
# built yet. Without this guard every "boot" fails before QEMU launches
# and the loop miscounts the no-ops as clean.
PRESET="${DUETOS_PRESET:-x86_64-debug}"
ISO="${REPO_ROOT}/build/${PRESET}/duetos.iso"
if [ ! -f "${ISO}" ]; then
    echo "[repro] ERROR: kernel ISO not found: ${ISO}" >&2
    echo "[repro]   Build it:        cmake --build build/${PRESET}" >&2
    echo "[repro]   Run from the WSL clone (cd ~/DuetOS), NOT /mnt/c — the" >&2
    echo "[repro]   Windows-mounted checkout has no build/ directory." >&2
    exit 2
fi

echo "[repro] SMP=${DUETOS_SMP} timeout=${DUETOS_TIMEOUT}s iterations=${ITERS}"
echo "[repro] logs under ${OUT_DIR}"

for i in $(seq 1 "${ITERS}"); do
    log="${OUT_DIR}/boot-${i}.log"
    "${REPO_ROOT}/tools/qemu/run.sh" >"${log}" 2>&1 || true

    # Sanity: a real boot always prints this banner early. Its absence
    # means run.sh never launched the guest (missing ISO/OVMF, wrong dir)
    # — abort loudly instead of miscounting a non-boot as "clean".
    if ! grep -aq "DuetOS kernel reached long mode" "${log}"; then
        echo "[repro] ERROR iteration ${i}: guest never booted (no kernel banner)." >&2
        echo "[repro]   Last lines of ${log}:" >&2
        tail -3 "${log}" >&2
        exit 3
    fi

    # Primary signal: the instrumentation named the UAF.
    if grep -aq -e "REACHABLE TASK ABOUT TO BE FREED" \
                -e "freed (reaped) task" \
                -e "PANIC" -e "TRIPLE" "${log}"; then
        echo ""
        echo "[repro] >>> HIT on iteration ${i} — instrumentation fired. Log: ${log}"
        echo "[repro] --- offending lines ---"
        grep -an -e "REACHABLE TASK ABOUT TO BE FREED" \
                 -e "freed (reaped) task" \
                 -e "PANIC" -e "TRIPLE" "${log}" | head -20
        echo "[repro] --- last reaper line before the hit ---"
        grep -a "sched/reaper" "${log}" | tail -1
        exit 10
    fi

    reaps="$(grep -ac 'sched/reaper : reaped task id' "${log}")"
    echo "[repro] iteration ${i}: clean (${reaps} reaps logged)"
    [ "${REAPER_KEEP_ALL:-0}" = "1" ] || rm -f "${log}"
done

echo ""
echo "[repro] ${ITERS} iterations, no instrumentation hit."
echo "[repro] If Krill still sees freezes with NO panic, the cause is outside the"
echo "[repro] sched-side instruments (e.g. an address space freed while still loaded"
echo "[repro] as CR3 on a peer core) — that needs the mm-side guard (Stage 2)."
echo "[repro] Otherwise try: REAPER_KEEP_ALL=1 DUETOS_SMP=8 DUETOS_TIMEOUT=120 $0 200"
exit 0

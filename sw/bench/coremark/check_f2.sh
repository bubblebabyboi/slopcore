#!/usr/bin/env bash
# Offline only. Require all four F2 transcripts unless checking the release pair.
set -euo pipefail
export LC_ALL=C
names=(normal-validation normal-performance frost-validation frost-performance)
if [[ ${1:-} == --release ]]; then
    names=(frost-validation frost-performance)
    shift
fi
[[ $# == 2 && $1 =~ ^agfi-[[:xdigit:]]+$ && -d $2 ]] ||
    { echo "usage: $0 [--release] EXPECTED_AGFI LOG_DIRECTORY" >&2; exit 2; }
sha256sum -c SHA256SUMS
check_run() {
    local name=$1 mode=$2 base=$3
    local field
    for field in slot=0 "afi=$agfi" vector_bits=0 l2_kib=0 build_clk_khz=250000 core_clk_hz=250000000 core_clk_khz=250000; do
        if [[ $(grep -c "^${field%%=*}=" "$base.info") != 1 ]] || ! grep -Fxq "$field" "$base.info"; then
            echo "$name: missing, ambiguous or wrong ${field%%=*}" >&2
            return 1
        fi
    done
    awk -v name="$name" -v mode="$mode" -v agfi="$agfi" -v flags="$(cat "$name.flags")" \
        -v bytes="$(wc -c <"$name.bin")" '
function bad(msg) { print name " rejected: " msg > "/dev/stderr"; failed=1; exit 1 }
function one(k) { if (++found[k] != 1) bad("duplicate " k) }
function delta(x) { return x < 0 ? -x : x }
BEGIN {
    n=25000; hz=250000000
    split("seedcrc crclist crcmatrix crcstate crcfinal", labels)
    split((mode=="performance" ? "0xe9f5 0xe714 0x1fd7 0x8e3a 0xcc42" : "0x18f2 0xe3c1 0x0747 0x8d84 0x80cd"), vals)
    crc="COREMARK CRC"
    for (i=1;i<=5;i++) crc=crc " " labels[i] "=" vals[i]
    crc=crc " (crcfinal matches the host reference)"
}
{sub(/\r$/, "")}
FILENAME==ARGV[1] {
    if ($0 ~ /ERROR|Errors detected|FAIL|MISMATCH|SLOP TRAP|COREMARK NOTE|Cannot validate/) bad("error on UART")
    if ($0 ~ /^SLOP PERF /) {
        one("timer")
        if ($0 !~ /^SLOP PERF region=0 cycles=[0-9]+ instret=[0-9]+$/) bad("timer fields")
        c=substr($4,8)+0; ir=substr($5,9)+0
        if (c<10*hz || ir<=0) bad("short region or missing retired instructions")
    }
    if ($0 ~ /^2K /) { one("seeds"); if ($0!="2K " mode " run parameters for coremark.") bad("seeds") }
    if ($0 ~ /^CoreMark Size/) { one("size"); if ($NF!=666) bad("size") }
    if ($0 ~ /^Total ticks/) { one("ticks"); if ($NF !~ /^[0-9]+$/ || $NF+0!=c) bad("ticks versus mcycle") }
    if ($0 ~ /^Total time /) { one("time"); if ($NF !~ /^[0-9]+[.][0-9]+$/ || delta($NF-c/hz)>0.00000051) bad("time") }
    if ($0 ~ /^Iterations +:/) { one("iterations"); if ($NF!=n) bad("iteration count") }
    if ($0 ~ /^Iterations\/Sec/) {
        one("rate"); rate=$NF
        if (c<=0 || rate !~ /^[0-9]+[.][0-9]+$/ || delta(rate-n*hz/c)>0.00000051) bad("rate")
    }
    if ($0 ~ /^Compiler version/) { one("gcc"); if ($NF!="GCC16.2.0") bad("compiler") }
    if ($0 ~ /^Compiler flags/) { one("flags"); if ($0!="Compiler flags   : " flags) bad("flags") }
    if ($0 ~ /^Memory location/) { one("memory"); if ($NF!="STACK") bad("memory") }
    for (i=1;i<=5;i++) if ($1 == (i==1 ? "" : "[0]") labels[i]) {
        one(labels[i]); if ($NF != vals[i]) bad("wrong " labels[i])
    }
    if ($0=="Correct operation validated. See README.md for run and reporting rules.") one("validated")
    if ($0 ~ /^CoreMark 1[.]0 /) {
        one("headline")
        if (mode!="performance" || $0!="CoreMark 1.0 : " rate " / GCC16.2.0 " flags " / STACK") bad("headline")
    }
    if ($0 ~ /^COREMARK .* run:/) {
        one("summary")
        if (c<=0 || $0!=sprintf("COREMARK %s run: iterations=%d cycles=%.0f instret=%.0f cycles/iteration=%.0f CoreMark/MHz=%.3f",
            mode,n,c,ir,int(c/n),int(n*1e9/c)/1000)) bad("summary")
    }
    if ($0 ~ /^COREMARK CRC/) { one("crc"); if ($0!=crc) bad("CRC summary") }
    if ($0=="COREMARK CHECK OK iterations=25000") one("checked")
    if ($0=="SLOP TEST PASS coremark") one("pass")
    next
}
/FAIL|TIMEOUT|INTERRUPTED|DETACHED|REBOOT|reboot|UART TX overflow|memory error|second-level cache: .* KiB, on/ { bad("host error or configuration") }
/^\[slop_host\] slot / { one("slot"); if ($3!="0:" || $5!=agfi ",") bad("image") }
/^\[slop_host\] no vector unit:/ { one("scalar") }
/^\[slop_host\] SoC released:/ { one("release"); if (!index($0,", caches on,")) bad("L1 disabled") }
/^\[slop_host\] loaded / {
    one("image")
    if (!index($0,name ".bin: " (bytes+0) " bytes at 0x80000000 ") || !index($0,", fully verified in ")) bad("load")
}
/^\[slop_host\] result:/ {
    one("host")
    if ($0 !~ /^\[slop_host\] result: PASS \(SLOP TEST PASS coremark\) after [0-9]+[.][0-9]+ s, [0-9]+ core cycles$/ ||
        $9+0<10 || $11+0<c) bad("incomplete host run")
}
/^\[slop_host\] measured core clock:/ {
    one("clock")
    if ($0 !~ /expected 250[.]0+ MHz\)$/ || $5 !~ /^[0-9]+[.][0-9]+$/ || delta($5-250)>0.25) bad("clock")
}
/^\[slop_host\] core clock during the run:/ {
    one("bound")
    if ($0 !~ /run: [0-9]+[.][0-9] Hz over [0-9]+[.][0-9] s \([+-][0-9.]+ ppm from nominal; error below [0-9]+[.][0-9]+ ppm\)$/) bad("clock uncertainty")
    measured=$7+0; err=($18+0.001)*1e-6
    # Account for both the host clock error and rounding in the printed rate.
    if (measured+0.05>hz*1.001*(1-err) || measured-0.05<hz*0.999*(1+err)) bad("clock or uncertainty")
    if ($10+0<10 || c*(1-err)<10*(measured+0.05)) bad("short duration")
}
/^\[slop_host\] traps:/ { one("traps"); if ($3!="0,") bad("traps") }
END {
    if (failed) exit 1
    fields="timer seeds size ticks time iterations rate gcc flags memory validated summary crc checked pass slot scalar image release host clock bound traps"
    if (mode=="performance") fields=fields " headline"
    nk=split(fields,keys)
    for (i=1;i<=nk;i++) if (!found[keys[i]]) bad("missing " keys[i])
    for (i=1;i<=5;i++) if (!found[labels[i]]) bad("missing " labels[i])
    printf "%s mcycle=%.0f minstret=%.0f measured_Hz=%.1f bound_ppm=%.3f",name,c,ir,measured,err*1e6
    if (mode=="performance") printf " CoreMark/MHz=%.6f CoreMark/s=%.6f",n*1e6/c,n*measured/c
    print ""
}' "$base.uart" "$base.host"
}

agfi=$1
# Do not report scores until both seed sets have passed for every requested build.
results=()
for name in "${names[@]}"; do
    result=$(check_run "$name" "${name#*-}" "$2/$name")
    results+=("$result")
done
printf '%s\n' "${results[@]}"

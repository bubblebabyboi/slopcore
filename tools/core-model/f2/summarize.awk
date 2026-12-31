# One complete bench.sh run on the single-hart F2 guest (#172).
# LC_ALL=C awk -f tools/core-model/f2/summarize.awk < guest.log > summary.tsv
# With -v by_pass=1, compare each pass across three fresh boots on one load.
# Do not print log text, or emit any rows until the whole run passes.
# Spread is 100 * (max - min) / median, undefined for a zero median.
BEGIN {
    if (by_pass && (by_pass != 1 || ARGC != 4)) fail("by_pass needs three boot logs")
    boot = 0
    # Exact stdout including the final LF on the pinned guest. See README.md.
    want["python"] = "e8d6b133d60a7125a626271731d8e960c2739d9eb04640dd4df9441d3282c9d3"
    want["ssh"] = "6103a94644491ac53d69b6f90a8c5fca8ac3a0a2d1c7b270203e054d87f27d9f"
    OFS = "\t"
    jobs = split("gcc python gzip ssh", job)
    n = split("wall_ns wall_cycles block_cycles enabled_ns running_ns cycles instructions branches " \
              "direction_misses jump_misses icache_misses dcache_misses itlb_misses dtlb_misses", metric)
}
# The same measured clock, counter set and output digests must hold across
# boots. The ordinal in bench.sh starts at 1 again on each boot.
FNR == 1 && by_pass {
    if (boot && (!finished || !input_seen)) fail("incomplete boot")
    finished = input_seen = ordinal = 0
    boot++
}
function fail(reason) {
    print "summarize.awk: line " NR ": " reason > "/dev/stderr"
    bad = 1
    exit 1
}
# Stay in the exact integer range of an awk double.
function uint(s) { return s ~ /^(0|[1-9][0-9]*)$/ && s + 0 <= 9007199254740991 }
function clock_rate(hz) {
    if (!uint(hz) || hz + 0 == 0 || hz + 0 > 4294967295) fail("invalid clock")
    if (clock_hz && clock_hz != hz + 0) fail("clock changed")
    clock_hz = hz + 0
}
# floor(ns * hz / 1e9), as in slop-count.c. Multiply three base-1000
# digits separately to avoid rounding the full product at a cycle boundary.
function wall_cycles(ns, hz,    i, carry) {
    for (i = 1; i <= 3; i++) {
        carry = int(((ns % 1000) * hz + carry) / 1000)
        ns = int(ns / 1000)
    }
    return ns * hz + carry
}
$1 ~ /^SLOP_(COUNT|BENCH)\r*$/ {
    sub(/\r+$/, "")
    if (finished) fail("record after completion")
    if ($1 == "SLOP_BENCH" && $2 == "finished") {
        if (NF != 3 || $3 != "failed=0") fail("benchmark failed")
        finished = 1
        next
    }
    for (k in f) delete f[k]
    for (i = 2; i <= NF; i++) {
        if (split($i, pair, "=") != 2 || !length(pair[2]) || pair[1] in f)
            fail("invalid or duplicate field")
        f[pair[1]] = pair[2]
    }
    if ($1 == "SLOP_BENCH" && "input_bytes" in f) {
        if (NF != 3 || input_seen++ || f["input_bytes"] !~ /^4000000$/) fail("invalid input size")
        clock_rate(f["clock_hz"])
        next
    }
    label = f["label"]
    run = f["run"]
    if (label !~ /^(gcc|python|gzip|ssh)$/ || run !~ /^[123]$/) fail("invalid workload or run")
    if (by_pass) {
        if (!input_seen || run != 1 + int(ordinal / (2 * jobs)) ||
            label != job[1 + int(ordinal / 2) % jobs] ||
            $1 != (ordinal % 2 ? "SLOP_BENCH" : "SLOP_COUNT")) fail("unexpected pass order")
        ordinal++
    }
    if ($1 == "SLOP_BENCH") {
        sha = f["sha256"]
        if (NF != 5 || f["result"] != "ok" || length(sha) != 64 || sha ~ /[^0-9a-f]/)
            fail("missing or failed output check")
        if (label in want && sha != want[label]) fail("incorrect workload output")
        if (checked[boot,label,run]++) fail("duplicate output check")
        # Force a string comparison even if the entire digest is decimal.
        if (label in digest && ("x" digest[label]) != ("x" sha)) fail("output changed")
        digest[label] = sha
        next
    }
    if (counted[boot,label,run]++) fail("duplicate counter record")
    if (f["status"] != "ok") fail("command or counters failed")
    clock_rate(f["clock_hz"])
    block = ("block_cycles" in f)
    # Marker, label, run, status, clock_hz and n metrics (one optional).
    if (NF != n + 4 + block) fail("missing or extra counter field")
    if (rows++ && block != has_block) fail("inconsistent block timer availability")
    has_block = block
    for (i = 1; i <= n; i++) {
        m = metric[i]
        if (m == "block_cycles" && !block) continue
        if (!uint(f[m]) || (f[m] + 0 == 0 && m !~ /_misses$/)) fail("invalid " m)
        sample[boot,label,m,run] = f[m] + 0
        if (by_pass) signature[boot] = signature[boot] "/" f[m]
    }
    if (f["enabled_ns"] != f["running_ns"]) fail("multiplexed counters")
    if (f["wall_cycles"] + 0 != wall_cycles(f["wall_ns"], clock_hz)) fail("wall clock mismatch")
}
END {
    if (bad) exit 1
    if (!finished) fail("missing completion")
    if (!input_seen) fail("missing input size")
    if (by_pass && boot != 3) fail("expected three nonempty boot logs")
    for (b = by_pass ? 1 : 0; b <= boot; b++) {
        for (j = 1; j <= jobs; j++)
            for (r = 1; r <= 3; r++)
                if (!counted[b,job[j],r] || !checked[b,job[j],r]) fail("incomplete set of runs")
        for (earlier = 1; earlier < b; earlier++)
            if (signature[earlier] == signature[b]) fail("duplicate boot measurements")
    }

    if (by_pass) printf "pass\t"
    print "label", "metric", "min", "median", "max", "spread_pct", "sha256", "clock_hz"
    if (by_pass) for (r = 1; r <= 3; r++) report(r)
    else report(0)
}
function report(pass,    j, label, i, m, lo, mid, hi, t, spread) {
    for (j = 1; j <= jobs; j++) {
        label = job[j]
        for (i = 1; i <= n; i++) {
            m = metric[i]
            if (m == "block_cycles" && !has_block) continue
            lo = pass ? sample[1,label,m,pass] : sample[0,label,m,1]
            mid = pass ? sample[2,label,m,pass] : sample[0,label,m,2]
            hi = pass ? sample[3,label,m,pass] : sample[0,label,m,3]
            if (lo > mid) { t = lo; lo = mid; mid = t }
            if (mid > hi) { t = mid; mid = hi; hi = t }
            if (lo > mid) { t = lo; lo = mid; mid = t }
            spread = mid ? sprintf("%.9g", 100 * (hi - lo) / mid) : "NA"
            if (pass) printf "%d\t", pass
            printf "%s\t%s\t%.0f\t%.0f\t%.0f\t%s\t%s\t%.0f\n", label, m, lo, mid, hi, spread, digest[label], clock_hz
        }
    }
}

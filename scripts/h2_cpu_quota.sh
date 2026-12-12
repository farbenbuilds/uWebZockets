#!/usr/bin/env sh
# Report the tightest visible CPU bandwidth limit for this process.
set -eu
export LC_ALL=C
if [ ! -r "$1" ]; then
    echo unknown
    exit 0
fi

awk -F: -v root="$2" '
    $2 == "" { unified = substr($0, length($1) + 3) }
    $2 ~ /(^|,)cpu(,|$)/ { legacy = substr($0, length($1) + length($2) + 3) }

    function read_line(path, line, status) {
        status = (getline line < path)
        close(path)
        return status == 1 ? line : ""
    }

    function observe(dir, quota, period, fields) {
        if (legacy) {
            quota = read_line(dir "/cpu.cfs_quota_us")
            period = read_line(dir "/cpu.cfs_period_us")
        } else {
            if (split(read_line(dir "/cpu.max"), fields, " ") != 2) return
            quota = fields[1]
            period = fields[2]
        }
        if (period !~ /^[0-9]+$/ || period <= 0) return
        if (quota == (legacy ? "-1" : "max")) {
            seen = 1
            return
        }
        if (quota !~ /^[0-9]+$/ || quota <= 0) return
        if (!limit || quota / period < limit) limit = quota / period
    }

    END {
        # A hybrid hierarchy can put the cpu controller on v1.
        group = legacy ? legacy : unified
        if (group ~ /^\// && group !~ /(^|\/)\.\.(\/|$)/) {
            while (1) {
                if (legacy) {
                    observe(root "/cpu" group)
                    observe(root "/cpu,cpuacct" group)
                    observe(root "/cpuacct,cpu" group)
                } else {
                    observe(root group)
                }
                if (group == "/") break
                sub(/\/[^/]*$/, "", group)
                if (!group) group = "/"
            }
        }
        if (limit) printf "%.3f cores\n", limit
        else print seen ? "unlimited" : "unknown"
    }
' "$1"

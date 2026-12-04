"""Summarise one load-test step for e2e/load.sh.

    python3 -I e2e/load_report.py <label> <perfdhcp output> <server log> <server state> <max drop %>

Reads perfdhcp's final report and the server's LOADSTAT lines (from
e2e/load_sampler.exs) and prints one result row. The last line is the verdict:
`VERDICT ok`, `VERDICT degraded` (drops above the limit) or `VERDICT down`
(the server was OOM-killed or exited). `<server state>` is `running`, `oom` or
`exited`.
"""
import re
import sys

label, perf_path, log_path, state, max_drop = sys.argv[1:6]
max_drop = float(max_drop)
perf = open(perf_path).read()
log = open(log_path).read()


def exchange(name):
    """Key/value lines of one '***Statistics for: NAME***' block of perfdhcp's report."""
    m = re.search(r"\*\*\*Statistics for: " + re.escape(name) + r"\*\*\*\n(.*?)(?:\n\*\*\*|\Z)", perf, re.S)
    if not m:
        return None
    stats = {}
    for line in m.group(1).splitlines():
        k, sep, v = line.partition(":")
        if sep:
            stats[k.strip()] = v.strip().split(" ")[0]
    return stats


def num(v):
    try:
        return float(v)
    except (TypeError, ValueError):
        return float("nan")


# perfdhcp --scenario avalanche: "It took 00:00:01.234567 to provision 500 clients."
avalanche = re.search(r"It took (\d+):(\d+):([\d.]+) to provision (\d+) clients", perf)
resent = re.search(r"Requests resent: (\d+)", perf)

samples = []
for line in log.splitlines():
    if line.startswith("LOADSTAT "):
        samples.append(dict(re.findall(r"(\w+)=(%\{[^}]*\}|\S+)", line)))


def peak(key):
    return max((int(s[key]) for s in samples if key in s), default=0)


def total(key):
    return sum(int(s[key]) for s in samples if key in s)


reasons = {}
for s in samples:
    for reason, n in re.findall(r"(\w+): (\d+)", s.get("fail_reasons", "")):
        reasons[reason] = reasons.get(reason, 0) + int(n)

do, ra = exchange("DISCOVER-OFFER"), exchange("REQUEST-ACK")
renew = exchange("REQUEST-ACK (renewal)")


def fmt(st, name):
    if not st:
        return f"{name}: no data"
    drop = num(st.get("drops ratio"))
    return (f"{name}: {st.get('received packets', '?')}/{st.get('sent packets', '?')} answered, "
            f"drops {drop:.1f}%, delay avg {num(st.get('avg delay')):.1f} ms max {num(st.get('max delay')):.1f} ms")


print(f"── {label}")
if avalanche:
    # perfdhcp prints this line even when interrupted, so count the ACKs.
    h, m, sec, n = avalanche.groups()
    bound = int(ra["received packets"]) if ra and ra.get("received packets", "").isdigit() else 0
    print(f"   {bound} of {n} clients bound after {int(h) * 3600 + int(m) * 60 + float(sec):.1f} s, "
          f"{resent.group(1) if resent else '?'} requests resent")
for st, name in ((do, "DISCOVER→OFFER"), (ra, "REQUEST→ACK"), (renew, "renew REQUEST→ACK")):
    if st or name != "renew REQUEST→ACK":
        print("   " + fmt(st, name))
print(f"   server: offered {total('offered')}, granted {total('granted')}, failed {total('failed')}"
      + (f" {reasons}" if reasons else "")
      + f"; peak handlers {peak('handlers')}, peak txn restarts {peak('restarts')}/s, "
      f"peak listener queue {peak('listener_q')}, peak memory {peak('mem_mb')} MB, leases at end "
      f"{samples[-1]['leases'] if samples else '?'}")

drops = [num(st.get("drops ratio")) for st in (do, ra, renew) if st]
if state != "running":
    print(f"   server {'was OOM-killed' if state == 'oom' else 'exited'}")
    print("VERDICT down")
elif avalanche:
    # Retransmissions are part of the scenario; what counts is that all are bound.
    print("VERDICT " + ("ok" if bound == int(n) else "degraded"))
elif not drops or any(d != d or d > max_drop for d in drops):  # d != d: NaN, nothing answered
    print("VERDICT degraded")
else:
    print("VERDICT ok")

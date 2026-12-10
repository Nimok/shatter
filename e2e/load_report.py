"""Summarise one load-test step for e2e/load.sh.

    python3 -I e2e/load_report.py <label> <perfdhcp output> <server log> <server state> <max drop %> [options]

<perfdhcp output> is one file, or several separated by commas (one per relay;
empty when every file comes in a --group),
whose exchanges are added up: answered and sent are summed, the average delay
is weighted by answered packets and the maximum is the largest of all. Options:

  --group NAME=FILE[,FILE...]   another set of perfdhcp outputs, reported under
                                its own heading (repeatable; steady uses one for
                                returning clients and one for new clients)
  --since T                     only LOADSTAT samples after server second T (a
                                step on a server that already ran another one)
  --rate R --seconds S          the target rate of new clients/s over S seconds;
                                the step is `clientlimited` if perfdhcp sent
                                fewer than 90% of R*S DISCOVERs
  --clients N                   clients that should end up bound (fill)
  --timeline W                  latency per W-second window, from perfdhcp's
                                `-x t` timestamps (fill), with the server's
                                peak memory, restarts and listener queue, the
                                time spent in lease-reaper sweeps, in Mnesia
                                log dumps and in rewriting whole tables to .DCD
                                files (disc_copies only), the longest garbage
                                collection over 50 ms and the number of Mnesia
                                system events in each window

Reads perfdhcp's final reports and the server's LOADSTAT lines (from
e2e/load_sampler.exs) and prints the result rows. The last line is the verdict:
`VERDICT ok`, `VERDICT degraded` (drops above the limit), `VERDICT
clientlimited` (perfdhcp could not send at the asked rate) or `VERDICT down`
(the server was OOM-killed or exited). `<server state>` is `running`, `oom` or
`exited`.
"""
import re
import sys

args = sys.argv[1:]
label, perf_arg, log_path, state, max_drop = args[:5]
max_drop = float(max_drop)
opts = {"group": []}
rest = args[5:]
while rest:
    key, val, rest = rest[0].lstrip("-"), rest[1], rest[2:]
    if key == "group":
        name, _, files = val.partition("=")
        opts["group"].append((name, files.split(",")))
    else:
        opts[key] = float(val)

groups = ([("", perf_arg.split(","))] if perf_arg else []) + opts["group"]
log = open(log_path).read()
since = opts.get("since", 0)


def num(v):
    try:
        return float(v)
    except (TypeError, ValueError):
        return float("nan")


def exchange(perf, name):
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


def combine(stats):
    """One exchange's statistics summed over relays (None where a relay has none)."""
    stats = [s for s in stats if s]
    if not stats:
        return None
    if len(stats) == 1:
        return stats[0]
    sent = sum(num(s.get("sent packets")) for s in stats)
    recv = sum(num(s.get("received packets")) for s in stats)
    avg = sum(num(s.get("avg delay")) * num(s.get("received packets")) for s in stats if num(s.get("received packets")) > 0)
    return {
        "sent packets": str(int(sent)),
        "received packets": str(int(recv)),
        "drops ratio": str(100.0 * (sent - recv) / sent) if sent else "nan",
        "avg delay": str(avg / recv) if recv else "nan",
        "max delay": str(max(num(s.get("max delay")) for s in stats)),
    }


def fmt(st, name):
    if not st:
        return f"{name}: no data"
    drop = num(st.get("drops ratio"))
    return (f"{name}: {st.get('received packets', '?')}/{st.get('sent packets', '?')} answered, "
            f"drops {drop:.1f}%, delay avg {num(st.get('avg delay')):.1f} ms max {num(st.get('max delay')):.1f} ms")


def short(st):
    if not st:
        return "no data"
    return (f"{st.get('received packets', '?')}/{st.get('sent packets', '?')} "
            f"avg {num(st.get('avg delay')):.2f} max {num(st.get('max delay')):.1f} ms")


samples = []
for line in log.splitlines():
    if line.startswith("LOADSTAT "):
        s = dict(re.findall(r"(\w+)=(%\{[^}]*\}|\S+)", line))
        if int(s.get("t", 0)) > since:
            samples.append(s)


def peak(key, ss=None):
    return max((int(s[key]) for s in (samples if ss is None else ss) if key in s), default=0)


def wsum(key, ss):
    return sum(int(s[key]) for s in ss if key in s)


def total(key):
    return sum(int(s[key]) for s in samples if key in s)


reasons = {}
for s in samples:
    for reason, n in re.findall(r"(\w+): (\d+)", s.get("fail_reasons", "")):
        reasons[reason] = reasons.get(reason, 0) + int(n)

EXCHANGES = (("DISCOVER-OFFER", "DISCOVER→OFFER"), ("REQUEST-ACK", "REQUEST→ACK"),
             ("REQUEST-ACK (renewal)", "renew REQUEST→ACK"))

print(f"── {label}")
drops = []
avalanche = bound = None
all_perfs = []
for gname, files in groups:
    perfs = [open(f).read() for f in files]
    all_perfs += perfs
    indent = "   "
    if gname:
        print(f"   {gname} ({len(files)} relay{'s' if len(files) > 1 else ''}):")
        indent = "     "
    if len(perfs) == 1:
        # perfdhcp --scenario avalanche: "It took 00:00:01.234567 to provision 500 clients."
        avalanche = re.search(r"It took (\d+):(\d+):([\d.]+) to provision (\d+) clients", perfs[0])
        resent = re.search(r"Requests resent: (\d+)", perfs[0])
    per_exchange = {key: [exchange(p, key) for p in perfs] for key, _ in EXCHANGES}
    combined = {key: combine(v) for key, v in per_exchange.items()}
    if avalanche:
        # perfdhcp prints this line even when interrupted, so count the ACKs.
        h, m, sec, n = avalanche.groups()
        ra = combined["REQUEST-ACK"]
        bound = int(ra["received packets"]) if ra and ra.get("received packets", "").isdigit() else 0
        print(f"{indent}{bound} of {n} clients bound after {int(h) * 3600 + int(m) * 60 + float(sec):.1f} s, "
              f"{resent.group(1) if resent else '?'} requests resent")
    for key, name in EXCHANGES:
        st = combined[key]
        if st or key != "REQUEST-ACK (renewal)":
            print(indent + fmt(st, name))
            if st:
                drops.append(num(st.get("drops ratio")))
    if len(perfs) > 1:
        for i, _ in enumerate(perfs):
            parts = [f"{name.split(' ')[0] if ' ' in name else name} {short(per_exchange[key][i])}"
                     for key, name in EXCHANGES if per_exchange[key][i]]
            print(f"{indent}  relay {i + 1}: " + "; ".join(parts))

client_limited = False
if "rate" in opts:
    sent = sum(num((exchange(p, "DISCOVER-OFFER") or {}).get("sent packets")) for p in all_perfs)
    achieved = sent / opts["seconds"]
    client_limited = achieved < 0.9 * opts["rate"]
    print(f"   offered load: {int(sent)} DISCOVERs = {achieved:.0f}/s of {opts['rate']:.0f}/s asked"
          + (" (perfdhcp could not keep up: the step says nothing about the server)" if client_limited else ""))

if "clients" in opts:
    acks = sum(num((exchange(p, "REQUEST-ACK") or {}).get("received packets")) for p in all_perfs)
    acks = 0 if acks != acks else int(acks)
    want = int(opts["clients"])
    granted = [s for s in samples if int(s.get("granted", 0)) > 0]
    span = (int(granted[-1]["t"]) - int(granted[0]["t"]) + 1) if granted else 0
    print(f"   bound {acks} of {want} clients ({want - acks} unanswered, not retried); server granted leases over {span} s")

timeline = []
if "timeline" in opts:
    width = opts["timeline"]

    def stamps(perf, name):
        """(sent, received) seconds since the relay's start, from perfdhcp -x t."""
        m = re.search(r"\*\*\*Timestamps for packets: " + re.escape(name) + r"\*\*\*\n(.*?)(?:\n\n|\n\*\*\*|\Z)", perf, re.S)
        out = []
        for a, b in re.findall(r"sent / received: (\S+) / (\S+)", m.group(1) if m else ""):
            out.append((iso_seconds(a), iso_seconds(b)))
        return out

    def iso_seconds(v):
        # Boost's to_iso_string of a duration: HHMMSS.ffffff (hours may have more digits).
        h, mi, s = re.match(r"(\d+)(\d\d)(\d\d(?:\.\d+)?)$", v).groups()
        return int(h) * 3600 + int(mi) * 60 + float(s)

    do = [x for p in all_perfs for x in stamps(p, "DISCOVER-OFFER")]
    ra = [x for p in all_perfs for x in stamps(p, "REQUEST-ACK")]
    if do and ra:
        end = max(r for _, r in ra)
        print(f"   all ACKs in after {end:.1f} s (first DISCOVER to last ACK, per relay clock; relays start within ~1 s)")
        # The server's second t covers (t-1, t]; its first busy second lines up with the relays' second 0.
        busy = [int(s["t"]) for s in samples if int(s.get("offered", 0)) > 0]
        t0 = (busy[0] - 1) if busy else None
        print(f"   {'window':>11} {'bound':>8}  {'DISCOVER→OFFER avg/max ms':>26}  {'REQUEST→ACK avg/max ms':>23}"
              f"  {'srv mem MB':>10} {'restarts/s':>10} {'listener q':>10} {'sweep ms':>8} {'dump ms':>7} {'dcd ms':>6} {'gc ms':>6} {'mnesia ev':>9}")
        bound_at = sorted(r for _, r in ra)
        k, j = 0, 0
        while k * width < end:
            lo, hi = k * width, (k + 1) * width
            dw = [r - s for s, r in do if lo <= s < hi]
            rw = [r - s for s, r in ra if lo <= s < hi]
            while j < len(bound_at) and bound_at[j] < hi:
                j += 1
            ss = [s for s in samples if t0 is not None and t0 + lo < int(s["t"]) <= t0 + hi]

            def am(xs):
                return f"{1000 * sum(xs) / len(xs):.2f} / {1000 * max(xs):.1f}" if xs else "-"

            print(f"   {lo:>4.0f}-{hi:<4.0f}s {j:>8}  {am(dw):>26}  {am(rw):>23}"
                  f"  {peak('mem_mb', ss) if ss else '-':>10} {peak('restarts', ss) if ss else '-':>10}"
                  f" {peak('listener_q', ss) if ss else '-':>10}"
                  f" {wsum('sweep_ms', ss) if ss else '-':>8} {wsum('dump_ms', ss) if ss else '-':>7}"
                  f" {wsum('dcd_ms', ss) if ss else '-':>6} {peak('gc_ms', ss) if ss else '-':>6}"
                  f" {wsum('mnesia_events', ss) if ss else '-':>9}")
            k += 1
    else:
        print("   no -x t timestamps in the perfdhcp output")

print(f"   server: offered {total('offered')}, granted {total('granted')}, failed {total('failed')}"
      + (f" {reasons}" if reasons else "")
      + f"; peak handlers {peak('handlers')}, peak txn restarts {peak('restarts')}/s, "
      f"peak listener queue {peak('listener_q')}, peak memory {peak('mem_mb')} MB, leases at end "
      f"{samples[-1]['leases'] if samples else '?'}")

if state != "running":
    print(f"   server {'was OOM-killed' if state == 'oom' else 'exited'}")
    print("VERDICT down")
elif avalanche:
    # Retransmissions are part of the scenario; what counts is that all are bound.
    print("VERDICT " + ("ok" if bound == int(avalanche.group(4)) else "degraded"))
elif not drops or any(d != d or d > max_drop for d in drops):  # d != d: NaN, nothing answered
    print("VERDICT degraded")
elif client_limited:
    print("VERDICT clientlimited")
else:
    print("VERDICT ok")

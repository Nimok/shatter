"""DHCP client for e2e/cluster.sh: talks to every Shatter node on the segment.

Like e2e/probe.py it encodes and parses DHCP by hand (no Shatter code), but it
is built for several servers answering at once. Prints one JSON object on
stdout; e2e/cluster.sh makes the PASS/FAIL decisions.

    python cluster_client.py discover [--wait S]
        One DISCOVER from a new MAC. Collects every OFFER for S seconds (default
        4) and does not REQUEST. Output: {"offers": [{"server", "ip"}, ...]}

    python cluster_client.py dora [--count N] [--rounds R]
        N clients (new MACs) at once: DISCOVER, wait for OFFERs, REQUEST one
        offer (a random server, so ACKs come from several nodes), wait for the
        ACK. Clients without an ACK retry with a new xid, up to R rounds
        (default 3). Output: {"clients": [{"mac", "offers": [servers],
        "ack": {"ip", "server"} | null, "nak": bool}]}
"""
import json
import random
import socket
import struct
import sys
import time

MAGIC = b"\x63\x82\x53\x63"
DISCOVER, OFFER, REQUEST, ACK, NAK = 1, 2, 3, 5, 6


def rmac():
    return "02:" + ":".join(f"{random.randint(0, 255):02x}" for _ in range(5))


def build(mtype, mac, xid, opts=()):
    hdr = struct.pack(
        "!BBBBIHH4s4s4s4s16s64s128s", 1, 1, 6, 0, xid, 0, 0x8000,
        b"\0" * 4, b"\0" * 4, b"\0" * 4, b"\0" * 4, bytes.fromhex(mac.replace(":", "")).ljust(16, b"\0"), b"", b"")
    body = MAGIC + bytes([53, 1, mtype])
    for code, val in opts:
        body += bytes([code, len(val)]) + val
    return hdr + body + b"\xff"


def parse(data):
    if len(data) < 241 or data[236:240] != MAGIC or data[0] != 2:
        return None
    xid = struct.unpack("!I", data[4:8])[0]
    opts, i = {}, 240
    while i + 1 < len(data) and data[i] != 255:
        if data[i] == 0:
            i += 1
            continue
        opts[data[i]] = data[i + 2:i + 2 + data[i + 1]]
        i += 2 + data[i + 1]
    if 53 not in opts or len(opts.get(54, b"")) != 4:
        return None
    mac = ":".join(f"{b:02x}" for b in data[28:34])
    return dict(xid=xid, mac=mac, type=opts[53][0], ip=socket.inet_ntoa(data[16:20]),
                server=socket.inet_ntoa(opts[54]), server_id=opts[54])


sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
# The DHCP network is internal (no default route), so the kernel will not
# route 255.255.255.255 anywhere unless the socket is tied to the interface.
sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, b"eth0")
sock.bind(("0.0.0.0", 68))


def send(pkt):
    sock.sendto(pkt, ("255.255.255.255", 67))


def receive(seconds, xids, want=None):
    """Replies whose xid is in `xids`, for `seconds` (or until `want(replies)` is true)."""
    out, deadline = [], time.time() + seconds
    while time.time() < deadline:
        sock.settimeout(max(0.01, deadline - time.time()))
        try:
            data, _ = sock.recvfrom(2048)
        except socket.timeout:
            break
        pkt = parse(data)
        if pkt and pkt["xid"] in xids:
            out.append(pkt)
            if want and want(out):
                break
    return out


def discover(wait):
    mac, xid = rmac(), random.getrandbits(32)
    send(build(DISCOVER, mac, xid, [(55, bytes([1, 3, 6, 51, 54]))]))
    offers = [p for p in receive(wait, {xid}) if p["type"] == OFFER and p["mac"] == mac]
    return {"offers": [{"server": p["server"], "ip": p["ip"]} for p in offers]}


def dora(count, rounds):
    clients = {rmac(): {"offers": [], "ack": None, "nak": False} for _ in range(count)}
    for _ in range(rounds):
        todo = [mac for mac, c in clients.items() if c["ack"] is None]
        if not todo:
            break
        xids = {random.getrandbits(32): mac for mac in todo}
        for xid, mac in xids.items():
            send(build(DISCOVER, mac, xid, [(55, bytes([1, 3, 6, 51, 54]))]))
        offers = {}
        for p in receive(3.0, xids):
            if p["type"] == OFFER and p["mac"] == xids[p["xid"]]:
                offers.setdefault(p["xid"], []).append(p)
        for xid, ps in offers.items():
            clients[xids[xid]]["offers"] = sorted({p["server"] for p in ps})
            chosen = random.choice(ps)
            send(build(REQUEST, xids[xid], xid, [(50, socket.inet_aton(chosen["ip"])), (54, chosen["server_id"])]))
        for p in receive(4.0, set(offers), want=lambda got: len(got) >= len(offers)):
            c = clients[xids[p["xid"]]]
            if p["type"] == ACK:
                c["ack"] = {"ip": p["ip"], "server": p["server"]}
            elif p["type"] == NAK:
                c["nak"] = True
    return {"clients": [dict(mac=mac, **c) for mac, c in clients.items()]}


def arg(name, default):
    return float(sys.argv[sys.argv.index(name) + 1]) if name in sys.argv else default


if sys.argv[1] == "discover":
    result = discover(arg("--wait", 4.0))
else:
    result = dora(int(arg("--count", 1)), int(arg("--rounds", 3)))
print(json.dumps(result))

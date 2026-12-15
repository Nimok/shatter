"""Independent DHCP client that probes Shatter over a real network.

DHCP is encoded and parsed by hand here (no Shatter code, no libraries), so
wire-format bugs that Shatter's own Packet module would hide in the ExUnit
tests (it is on both sides there) show up here.

One line per check: PASS / FAIL / GAP (known, tracked limitation) / NOTE.
Exits 1 if anything FAILs. GAPs do not fail the run; when one is fixed it
turns into a PASS, and its check should then become a hard `check`.

Run through e2e/run.sh, which provides the network, the server and the pools
(e2e/pools.json, created through POST /pools, with NET standing for the run's
network prefix). The constants below must match those pools.
"""
import os
import random
import socket
import struct
import sys
import threading
import time

# The first three octets of the run's /24 (10.77.<slot>, from run.sh).
NET = os.environ.get("NET", "10.77.0")
SERVER = os.environ.get("SERVER", f"{NET}.2")
# The probe's own address. run.sh puts it inside the local pool (its last
# address) so that the probe can lease it: the server answers a RENEWING /
# REBINDING / INFORM client by unicast to ciaddr:68, and only an address that
# is really configured on this container's interface gets that reply here.
ME = os.environ["ME"]
GATEWAY = f"{NET}.1"
LEASE = 30
LOCAL_RANGE = {f"{NET}.{i}" for i in range(100, 120)}
RELAY_RANGE = {f"{NET}.{i}" for i in range(200, 210)}
MAGIC = b"\x63\x82\x53\x63"
DISCOVER, OFFER, REQUEST, DECLINE, ACK, NAK, RELEASE, INFORM = 1, 2, 3, 4, 5, 6, 7, 8
NAMES = {2: "OFFER", 5: "ACK", 6: "NAK"}

results = []
acked = []  # (ip, mac, t): no IP may be ACKed to two MACs within one lease


def report(status, name, detail=""):
    results.append((status, name))
    print(f"{status:4} {name}{(' — ' + detail) if detail else ''}", flush=True)


def check(name, cond, detail=""):
    report("PASS" if cond else "FAIL", name, detail)
    return cond


# ── Wire format ─────────────────────────────────────────────────────────────

def rmac():
    return "02:" + ":".join(f"{random.randint(0, 255):02x}" for _ in range(5))


def macb(mac):
    return bytes.fromhex(mac.replace(":", ""))


def ip(s):
    return socket.inet_aton(s)


def build(mtype, mac, xid, *, ciaddr="0.0.0.0", giaddr="0.0.0.0", hops=0, hlen=6, flags=0, opts=(), magic=MAGIC):
    hdr = struct.pack(
        "!BBBBIHH4s4s4s4s16s64s128s", 1, 1, hlen, hops, xid, 0, flags,
        ip(ciaddr), b"\0" * 4, b"\0" * 4, ip(giaddr), macb(mac).ljust(16, b"\0"), b"", b"")
    body = magic + bytes([53, 1, mtype])
    for code, val in opts:
        body += bytes([code, len(val)]) + val
    return hdr + body + b"\xff"


def parse(data):
    """Strict parse: returns (packet or None, list of problems)."""
    problems = []
    if len(data) < 241:
        return None, [f"too short ({len(data)} bytes)"]
    op, htype, hlen, hops, xid, secs, flags = struct.unpack("!BBBBIHH", data[:12])
    addrs = [socket.inet_ntoa(data[i:i + 4]) for i in (12, 16, 20, 24)]
    if data[236:240] != MAGIC:
        return None, ["bad magic cookie"]
    opts, order, i, ended = {}, [], 240, False
    while i < len(data):
        c = data[i]
        if c == 255:
            ended = True
            break
        if c == 0:
            i += 1
            continue
        if i + 1 >= len(data) or i + 2 + data[i + 1] > len(data):
            problems.append(f"option {c} overruns the packet")
            break
        opts[c] = data[i + 2:i + 2 + data[i + 1]]
        order.append(c)
        i += 2 + data[i + 1]
    if not ended:
        problems.append("no END option")
    if op != 2:
        problems.append(f"op={op}")
    if htype != 1 or hlen != 6:
        problems.append(f"htype/hlen={htype}/{hlen}")
    mtype = opts.get(53, b"\0")[0]
    for code, size in ((53, 1), (54, 4)):
        if code not in opts or len(opts[code]) != size:
            problems.append(f"option {code} missing or wrong length")
    if mtype in (OFFER, ACK):
        # An ACK to DHCPINFORM (yiaddr 0) grants no lease, so has no lease time.
        for code, size in ((1, 4), (51, 4)) if addrs[1] != "0.0.0.0" else ((1, 4),):
            if len(opts.get(code, b"")) != size:
                problems.append(f"option {code} missing or wrong length")
        for code in (3, 6):
            if code not in opts or len(opts[code]) % 4:
                problems.append(f"option {code} missing or not a multiple of 4")
    return dict(op=op, xid=xid, flags=flags, ciaddr=addrs[0], yiaddr=addrs[1], siaddr=addrs[2],
                giaddr=addrs[3], chaddr=data[28:44], opts=opts, order=order, type=mtype,
                size=len(data)), problems


wire_problems = set()
short_packets = set()


def note_wire(pkt, problems):
    for p in problems:
        wire_problems.add(f"{NAMES.get(pkt['type'], pkt['type'])}: {p}")
    if pkt["size"] < 300:
        short_packets.add(pkt["size"])


def collect(sock, xid, mac, timeout=1.5, want=1):
    """Server replies for this xid + chaddr, until `want` arrive or the timeout passes."""
    out, deadline = [], time.time() + timeout
    while time.time() < deadline and len(out) < want:
        sock.settimeout(max(0.01, deadline - time.time()))
        try:
            data, (src, sport) = sock.recvfrom(2048)
        except socket.timeout:
            break
        pkt, problems = parse(data)
        if pkt is None or pkt["op"] != 2 or pkt["xid"] != xid or pkt["chaddr"][:6] != macb(mac):
            continue
        if src != SERVER or sport != 67:
            problems.append(f"reply came from {src}:{sport}")
        note_wire(pkt, problems)
        out.append(pkt)
    return out


# ── Sockets: a client on 68 (gets broadcast replies) and a relay agent on 67 ─

client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
client.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
client.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
client.bind(("0.0.0.0", 68))

relay = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
relay.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
relay.bind(("0.0.0.0", 67))


def bcast(pkt):
    client.sendto(pkt, ("255.255.255.255", 67))


def via_relay(pkt):
    relay.sendto(pkt, (SERVER, 67))


def nx():
    return random.getrandbits(32)


def dora(mac, *, server_id=True):
    xid = nx()
    bcast(build(DISCOVER, mac, xid, opts=[(55, bytes([1, 3, 6, 51, 54]))]))
    offers = collect(client, xid, mac)
    if not offers:
        return xid, None, None
    offer = offers[0]
    opts = [(50, ip(offer["yiaddr"]))] + ([(54, offer["opts"][54])] if server_id else [])
    bcast(build(REQUEST, mac, xid, opts=opts))
    reply = collect(client, xid, mac)
    reply = reply[0] if reply else None
    if reply and reply["type"] == ACK:
        acked.append((reply["yiaddr"], mac, time.time()))
    return xid, offer, reply


def is_ack(reply):
    return reply is not None and reply["type"] == ACK


def burst(n, window=3.0):
    """n DISCOVERs from n new MACs at once; returns the IPs offered."""
    xids = {nx(): rmac() for _ in range(n)}
    offers, lock = {}, threading.Lock()

    def listen():
        deadline = time.time() + window
        while time.time() < deadline:
            client.settimeout(0.2)
            try:
                data, _ = client.recvfrom(2048)
            except socket.timeout:
                continue
            pkt, problems = parse(data)
            if pkt and pkt["op"] == 2 and pkt["type"] == OFFER and pkt["xid"] in xids:
                note_wire(pkt, problems)
                with lock:
                    offers[pkt["xid"]] = pkt["yiaddr"]

    t = threading.Thread(target=listen)
    t.start()
    for xid, mac in xids.items():
        bcast(build(DISCOVER, mac, xid))
    t.join()
    return list(offers.values())


def sleep_until(t):
    time.sleep(max(0.0, t - time.time()))


# ── Scenarios ───────────────────────────────────────────────────────────────

def s_basic():
    _, offer, ack = dora(rmac())
    if not check("DORA: OFFER received", offer):
        return
    o = offer["opts"]
    check("OFFER yiaddr is in the local pool", offer["yiaddr"] in LOCAL_RANGE, offer["yiaddr"])
    check("OFFER subnet mask (1) = 255.255.255.0", o.get(1) == ip("255.255.255.0"))
    check("OFFER router (3) = gateway", o.get(3) == ip(GATEWAY))
    check("OFFER DNS (6) = 1.1.1.1, 8.8.8.8", o.get(6) == ip("1.1.1.1") + ip("8.8.8.8"))
    check("OFFER lease time (51) = 30 s", o.get(51) == struct.pack("!I", LEASE))
    check("OFFER server id (54) = server's own IP", o.get(54) == ip(SERVER), socket.inet_ntoa(o.get(54, b"\0" * 4)))
    check("DORA: ACK for the offered IP", is_ack(ack) and ack["yiaddr"] == offer["yiaddr"],
          NAMES.get(ack["type"]) if ack else "no reply")


def s_retransmit():
    mac, xid = rmac(), nx()
    bcast(build(DISCOVER, mac, xid))
    first = collect(client, xid, mac)
    bcast(build(DISCOVER, mac, xid))
    second = collect(client, xid, mac)
    check("Retransmitted DISCOVER (same xid) gets the OFFER again, same IP",
          first and second and first[0]["yiaddr"] == second[0]["yiaddr"],
          f"{len(first)} then {len(second)} offers")


def s_shared_xid():
    a, b, xid = rmac(), rmac(), nx()
    bcast(build(DISCOVER, a, xid))
    oa = collect(client, xid, a)
    bcast(build(DISCOVER, b, xid))
    ob = collect(client, xid, b)
    check("Two clients with the same xid both get OFFERs, different IPs",
          oa and ob and oa[0]["yiaddr"] != ob[0]["yiaddr"],
          f"{oa[0]['yiaddr'] if oa else '-'} / {ob[0]['yiaddr'] if ob else '-'}")


def s_rediscover_while_bound():
    mac = rmac()
    _, _, first = dora(mac)
    if not check("Re-DISCOVER: initial lease", is_ack(first)):
        return
    _, _, again = dora(mac)
    check("Client that DISCOVERs again while bound is ACKed the same IP (reboot)",
          is_ack(again) and again["yiaddr"] == first["yiaddr"],
          NAMES.get(again["type"]) if again else "no reply")


def s_other_server():
    mac, xid = rmac(), nx()
    bcast(build(DISCOVER, mac, xid))
    offer = collect(client, xid, mac)
    if not check("Other-server REQUEST: OFFER received", offer):
        return
    bcast(build(REQUEST, mac, xid, opts=[(50, ip(offer[0]["yiaddr"])), (54, ip(f"{NET}.99"))]))
    check("REQUEST naming another server gets no reply", not collect(client, xid, mac))
    # RFC 2131 §3.1 step 4: the client declined our offer, so it is withdrawn.
    other, xid2 = rmac(), nx()
    bcast(build(DISCOVER, other, xid2, opts=[(50, ip(offer[0]["yiaddr"]))]))
    r = collect(client, xid2, other)
    check("…and our offer is withdrawn: another client asking for that address is offered it",
          r and r[0]["yiaddr"] == offer[0]["yiaddr"], r[0]["yiaddr"] if r else "no offer")
    bcast(build(REQUEST, mac, xid, opts=[(50, ip(offer[0]["yiaddr"])), (54, ip(SERVER))]))
    r = collect(client, xid, mac)
    check("…a late REQUEST to us for the withdrawn offer is not ACKed",
          not (r and r[0]["type"] == ACK), NAMES.get(r[0]["type"]) if r else "no reply")


def s_nak():
    mac, xid = rmac(), nx()
    bcast(build(DISCOVER, mac, xid))
    offer = collect(client, xid, mac)
    if not check("NAK: OFFER received", offer):
        return
    bcast(build(REQUEST, mac, xid, opts=[(50, ip(f"{NET}.250")), (54, ip(SERVER))]))
    r = collect(client, xid, mac)
    check("REQUEST for a different IP gets a NAK",
          r and r[0]["type"] == NAK and r[0]["yiaddr"] == "0.0.0.0", NAMES.get(r[0]["type"]) if r else "no reply")


def s_malformed():
    mac = rmac()
    client.sendto(b"\x01" * 100, (SERVER, 67))
    client.sendto(build(DISCOVER, mac, nx(), magic=b"\xde\xad\xbe\xef"), (SERVER, 67))
    client.sendto(build(DISCOVER, mac, nx())[:250], (SERVER, 67))  # cut off mid-options
    client.sendto(build(DISCOVER, mac, nx(), hlen=255), (SERVER, 67))
    time.sleep(0.5)
    _, _, ack = dora(rmac())
    check("Server still answers after truncated / bad-cookie / bad-hlen packets", is_ack(ack))


def s_relay():
    mac, xid = rmac(), nx()
    via_relay(build(DISCOVER, mac, xid, giaddr=ME, hops=1))
    offer = collect(relay, xid, mac)
    if not check("Relayed DISCOVER: OFFER sent back to the relay (giaddr:67)", offer):
        return
    check("Relayed OFFER comes from the relay pool, giaddr echoed",
          offer[0]["yiaddr"] in RELAY_RANGE and offer[0]["giaddr"] == ME, offer[0]["yiaddr"])
    via_relay(build(REQUEST, mac, xid, giaddr=ME, hops=1, opts=[(50, ip(f"{NET}.250")), (54, ip(SERVER))]))
    nak = collect(relay, xid, mac)
    check("Relayed NAK has the broadcast flag set",
          nak and nak[0]["type"] == NAK and nak[0]["flags"] & 0x8000, hex(nak[0]["flags"]) if nak else "no reply")


def nak_then_ack(send, sock, mac, extra, **kw):
    """DISCOVER, REQUEST for an address we weren't offered (NAK), DISCOVER again, REQUEST
    for the offer (ACK). extra(step) gives the options to add to each message. Returns
    (reply name expected, options sent, reply or None) for each step."""
    out, xid, offered = [], nx(), "0.0.0.0"
    for mtype, want, req in ((DISCOVER, "OFFER", None), (REQUEST, "NAK", f"{NET}.250"),
                             (DISCOVER, "OFFER", None), (REQUEST, "ACK", "offered")):
        if mtype == DISCOVER:
            xid = nx()
        sent = extra(want)
        opts = sent if req is None else [(50, ip(offered if req == "offered" else req)), (54, ip(SERVER))] + sent
        send(build(mtype, mac, xid, opts=opts, **kw))
        r = collect(sock, xid, mac)
        r = r[0] if r else None
        if mtype == DISCOVER and r:
            offered = r["yiaddr"]
        out.append((want, sent, r))
    return out


def echo_detail(r):
    if r is None:
        return "no reply"
    return f"got {NAMES.get(r['type'], r['type'])}, options {r['order']}"


def s_client_id():
    # RFC 6842 §3: the server MUST echo option 61 in OFFER, ACK and NAK.
    mac = rmac()
    cid = b"\x00probe-" + os.urandom(4).hex().encode()  # type 0: not derived from chaddr
    for want, sent, r in nak_then_ack(bcast, client, mac, lambda _: [(61, cid)]):
        check(f"Client identifier (61) echoed unchanged in the {want}",
              r is not None and NAMES.get(r["type"]) == want and r["opts"].get(61) == cid, echo_detail(r))


def s_relay_agent_info():
    # RFC 3046 §2.2: echo option 82 unchanged in every reply, as the last option. Each message
    # carries a different circuit ID, so a reply must copy the one from the message it answers.
    mac, remote_id = rmac(), os.urandom(6)

    def agent_info(step):
        circuit = f"probe/{step}".encode()
        return [(82, bytes([1, len(circuit)]) + circuit + bytes([2, len(remote_id)]) + remote_id)]

    for want, sent, r in nak_then_ack(via_relay, relay, mac, agent_info, giaddr=ME, hops=1):
        check(f"Relay agent information (82) echoed unchanged, last, in the relayed {want}",
              r is not None and NAMES.get(r["type"]) == want and r["opts"].get(82) == sent[0][1]
              and r["order"][-1] == 82, echo_detail(r))


def s_moving_client():
    mac = rmac()
    _, _, ack = dora(mac)
    if not check("Moving client: local lease", is_ack(ack)):
        return
    xid = nx()
    via_relay(build(DISCOVER, mac, xid, giaddr=ME, hops=1))
    offer = collect(relay, xid, mac)
    check("Client moving to a relayed subnet gets an IP from that pool, not its old one",
          offer and offer[0]["yiaddr"] in RELAY_RANGE,
          f"had {ack['yiaddr']}, offered {offer[0]['yiaddr'] if offer else '-'}")


def reply_name(r):
    return NAMES.get(r[0]["type"], r[0]["type"]) if r else "no reply"


def s_renew_rebind():
    """Leases the probe's own address (ME), so the unicast replies to ciaddr reach us."""
    mac, xid = rmac(), nx()
    bcast(build(DISCOVER, mac, xid, opts=[(50, ip(ME))]))
    offer = collect(client, xid, mac)
    if not check("DISCOVER with option 50 = a free pool address is offered exactly that address",
                 offer and offer[0]["yiaddr"] == ME, offer[0]["yiaddr"] if offer else "no offer"):
        return
    bcast(build(REQUEST, mac, xid, opts=[(50, ip(ME)), (54, ip(SERVER))]))
    r = collect(client, xid, mac)
    if not check("Renewal: initial lease on the probe's own address", r and r[0]["type"] == ACK, reply_name(r)):
        return
    acked.append((ME, mac, time.time()))

    time.sleep(2)  # so a reset lease clock is distinguishable from the original one
    xid = nx()
    client.sendto(build(REQUEST, mac, xid, ciaddr=ME), (SERVER, 67))  # RENEWING: unicast, ciaddr, no 50/54
    r = collect(client, xid, mac)
    check("RENEWING REQUEST (unicast, ciaddr) is ACKed by unicast to ciaddr:68 with a full lease",
          r and r[0]["type"] == ACK and r[0]["yiaddr"] == ME and r[0]["ciaddr"] == ME
          and r[0]["opts"].get(51) == struct.pack("!I", LEASE), reply_name(r))

    xid = nx()
    bcast(build(REQUEST, mac, xid, ciaddr=ME))  # REBINDING: broadcast, ciaddr, no 50/54
    r = collect(client, xid, mac)
    check("REBINDING REQUEST (broadcast, ciaddr) is ACKed", r and r[0]["type"] == ACK and r[0]["yiaddr"] == ME,
          reply_name(r))

    other, xid = rmac(), nx()
    client.sendto(build(REQUEST, other, xid, ciaddr=ME), (SERVER, 67))
    r = collect(client, xid, other)
    check("RENEWING an address leased to another MAC is NAKed", r and r[0]["type"] == NAK, reply_name(r))


def s_init_reboot():
    mac = rmac()
    _, _, ack = dora(mac)
    if not check("INIT-REBOOT: initial lease", is_ack(ack)):
        return
    leased, xid = ack["yiaddr"], nx()
    bcast(build(REQUEST, mac, xid, opts=[(50, ip(leased))]))  # INIT-REBOOT: option 50, no 54, ciaddr 0
    r = collect(client, xid, mac)
    check("INIT-REBOOT for the client's own address is ACKed", r and r[0]["type"] == ACK and r[0]["yiaddr"] == leased,
          reply_name(r))
    other, xid = rmac(), nx()
    bcast(build(REQUEST, other, xid, opts=[(50, ip(leased))]))
    r = collect(client, xid, other)
    check("INIT-REBOOT for an address leased to another MAC is NAKed",
          r and r[0]["type"] == NAK and r[0]["yiaddr"] == "0.0.0.0", reply_name(r))
    stranger, xid = rmac(), nx()
    bcast(build(REQUEST, stranger, xid, opts=[(50, ip("192.168.7.7"))]))
    r = collect(client, xid, stranger)
    check("INIT-REBOOT for an address on another subnet is NAKed", r and r[0]["type"] == NAK, reply_name(r))
    stranger, xid = rmac(), nx()
    bcast(build(REQUEST, stranger, xid, opts=[(50, ip(f"{NET}.5"))]))
    r = collect(client, xid, stranger)
    check("INIT-REBOOT for an address on our subnet but outside our range gets no reply (split scope)",
          not r, reply_name(r))


def s_release():
    mac = rmac()
    _, _, ack = dora(mac)
    if not check("RELEASE: initial lease", is_ack(ack)):
        return
    leased = ack["yiaddr"]
    client.sendto(build(RELEASE, mac, nx(), ciaddr=leased, opts=[(54, ip(SERVER))]), (SERVER, 67))
    time.sleep(0.5)
    other, xid = rmac(), nx()
    bcast(build(DISCOVER, other, xid, opts=[(50, ip(leased))]))
    offer = collect(client, xid, other)
    check("After RELEASE, another MAC DISCOVERing with option 50 = that address is offered exactly it",
          offer and offer[0]["yiaddr"] == leased, f"released {leased}, offered {offer[0]['yiaddr'] if offer else '-'}")


def s_decline():
    mac = rmac()
    _, _, ack = dora(mac)
    if not check("DECLINE: initial lease", is_ack(ack)):
        return
    declined = ack["yiaddr"]
    bcast(build(DECLINE, mac, nx(), opts=[(50, ip(declined)), (54, ip(SERVER))]))
    time.sleep(0.5)
    other, xid = rmac(), nx()
    bcast(build(DISCOVER, other, xid, opts=[(50, ip(declined))]))
    offer = collect(client, xid, other)
    check("A DECLINEd address is not offered again, even when requested",
          offer and offer[0]["yiaddr"] != declined, f"declined {declined}, offered {offer[0]['yiaddr'] if offer else '-'}")


def s_inform():
    mac, xid = rmac(), nx()
    client.sendto(build(INFORM, mac, xid, ciaddr=ME), (SERVER, 67))
    r = collect(client, xid, mac)
    if not check("INFORM is ACKed (by unicast to ciaddr:68)", r and r[0]["type"] == ACK, reply_name(r)):
        return
    a = r[0]
    check("INFORM ACK carries configuration only: yiaddr 0, no lease time (51), mask/router/DNS present",
          a["yiaddr"] == "0.0.0.0" and 51 not in a["opts"] and a["opts"].get(1) == ip("255.255.255.0")
          and a["opts"].get(3) == ip(GATEWAY) and a["opts"].get(6) == ip("1.1.1.1") + ip("8.8.8.8"),
          f"yiaddr {a['yiaddr']}, options {sorted(a['opts'])}")


def s_exhaustion_expiry_and_extension():
    """Fills the pool, checks expiry frees IPs and that a re-ACK extends a lease.

    t0     holder gets a lease; a burst takes every other free IP
    t0+20  holder DISCOVERs again → re-ACKed, lease now runs to t0+50
    t0+35  everything from t0 has expired; a second burst must get those IPs
           back but must NOT get the holder's IP
    """
    holder = rmac()
    _, _, first = dora(holder)
    if not check("Exhaustion: holder's initial lease", is_ack(first)):
        return
    held, t0, t0_mono = first["yiaddr"], time.time(), time.monotonic()
    at = {}  # when each step ran, as seconds after t0, for the failure details

    ips = burst(30)
    check(f"Burst of 30 DISCOVERs: {len(ips)} OFFERs, no IP offered twice", ips and len(ips) == len(set(ips)),
          f"{len(ips)} offers, {len(set(ips))} distinct")
    check("Burst: every offered IP is inside the local pool", set(ips) <= LOCAL_RANGE)
    check("Burst: the holder's bound IP was not offered to anyone else", held not in ips)
    late, xid = rmac(), nx()
    bcast(build(DISCOVER, late, xid))
    check("Pool exhausted: one more DISCOVER gets no OFFER", not collect(client, xid, late))

    sleep_until(t0 + 20)
    at["re-DISCOVER"] = time.time() - t0
    _, _, again = dora(holder)
    at["re-ACK"] = time.time() - t0
    check("Exhausted pool: holder re-DISCOVERing while bound is still ACKed its IP",
          is_ack(again) and again["yiaddr"] == held, NAMES.get(again["type"]) if again else "no reply")

    report("NOTE", f"waiting until t0+{LEASE + 5} s for the t0 leases and offers to expire …")
    sleep_until(t0 + LEASE + 5)
    at["second burst"] = time.time() - t0
    ips2 = burst(30)
    at["second burst done"] = time.time() - t0
    check("After expiry the pool hands out IPs again (time-based expiry)", ips2, f"{len(ips2)} offers")
    # On a failure, name the holder and the timing so the server log can be searched.
    when = time.strftime("%H:%M:%S", time.gmtime(t0)) + f".{int(t0 % 1 * 1000):03d} UTC"
    steps = ", ".join(f"{k} at t0+{v:.1f} s" for k, v in at.items())
    name = "A lease re-ACKed at t0+20 s is still held at t0+35 s (the ACK restarts the lease clock)"
    if at["second burst done"] - at["re-DISCOVER"] >= LEASE:
        # The probe (or the whole Docker VM) was stalled, so the lease had ended
        # by the time it looked: the check says nothing about the server. A
        # wall clock that ran ahead of the monotonic one means the VM's clock was
        # stepped forward, as when the host wakes from sleep (#36).
        jump = (time.time() - t0) - (time.monotonic() - t0_mono)
        why = (f"the wall clock jumped {jump:.0f} s ahead of the monotonic clock, as when the host wakes from sleep"
               if jump > 2 else "the probe or the server was held up (an overloaded or paused Docker VM?)")
        report("FAIL", name, f"not checked, the run stalled: the second burst ended at t0+{at['second burst done']:.0f} s, "
                             f"when the re-ACKed lease may already have ended (it began by t0+{at['re-DISCOVER']:.0f} s, "
                             f"lease {LEASE} s); {why} "
                             f"({steps}). Rerun it")
    else:
        check(name, held not in ips2, f"{held} was offered to someone else (holder {holder}, t0 {when}; {steps})"
              if held in ips2 else f"{held} was not offered to someone else")


def s_no_double_binding():
    clashes = [(a, b) for i, a in enumerate(acked) for b in acked[i + 1:]
               if a[0] == b[0] and a[1] != b[1] and abs(a[2] - b[2]) < LEASE]
    check("No IP was ACKed to two different MACs within one lease period", not clashes, str(clashes[:3]))


# s_renew_rebind goes first: it needs ME, the pool's last address, still free.
for scenario in (s_renew_rebind, s_basic, s_retransmit, s_shared_xid, s_rediscover_while_bound, s_other_server, s_nak,
                 s_malformed, s_relay, s_moving_client, s_client_id, s_relay_agent_info, s_init_reboot, s_release,
                 s_decline, s_inform,
                 s_exhaustion_expiry_and_extension, s_no_double_binding):
    try:
        scenario()
    except Exception as e:  # a crash in one scenario is a FAIL, not a stop
        report("FAIL", f"{scenario.__name__} raised {e!r}")

check("Every reply parsed strictly (lengths, END option, required options)", not wire_problems,
      "; ".join(sorted(wire_problems)))
if short_packets:
    report("NOTE", f"replies are {min(short_packets)}–{max(short_packets)} bytes; BOOTP-era clients and some relays "
                   "drop packets under 300 bytes (ISC dhcpd and dnsmasq pad to 300)")

fails = sum(1 for s, _ in results if s == "FAIL")
print(f"\nprobe: {sum(1 for s, _ in results if s == 'PASS')} pass, {fails} fail, "
      f"{sum(1 for s, _ in results if s == 'GAP')} known gaps", flush=True)
sys.exit(1 if fails else 0)

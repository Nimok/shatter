# How ISC DHCP failover and Kea HA stay safe through a partition

Research for issue #46 (wayfinder map #44). Question: how do the DHCP failover protocol (as implemented by ISC DHCP) and Kea's HA hook stop an address being held by two clients through a partition, what does each still allow during one, and what clock assumptions do they make? The last section draws implications for bounded renewals on a Shatter node cut off from its cell's majority under ADR 0001 (never two clients on one address).

Statements in sections 1 to 4 are what the sources say, cited by section or file and line. Paragraphs marked **Inference** are mine.

## Sources

| Tag | Source | Version read |
|-----|--------|--------------|
| [FO] | draft-ietf-dhc-failover-12, "DHCP Failover Protocol", <https://www.ietf.org/archive/id/draft-ietf-dhc-failover-12.txt> | March 2003 (expired draft; never published as an RFC) |
| [ISC-man] | ISC DHCP `dhcpd.conf(5)`, section "DHCP FAILOVER" and the peer statements, <https://github.com/isc-projects/dhcp/blob/2cee61e8d9db587f0598dc9e897d9f07e81aaaa5/server/dhcpd.conf.5> | commit `2cee61e` |
| [ISC-src] | ISC DHCP `server/failover.c` and `server/dhcp.c`, same commit | commit `2cee61e` |
| [Kea] | Kea ARM, "`libdhcp_ha.so`: High Availability Outage Resilience", <https://kea.readthedocs.io/en/latest/arm/hooks-ha.html>; source `doc/sphinx/arm/hooks-ha.rst` at <https://github.com/isc-projects/kea/blob/1165ddb789791731f9d372f4679730ed6fa04045/doc/sphinx/arm/hooks-ha.rst> | commit `1165ddb` |
| [Kea-src] | Kea `src/hooks/dhcp/high_availability/ha_service.cc`, same commit | commit `1165ddb` |
| [2131] | RFC 2131, "Dynamic Host Configuration Protocol", <https://www.rfc-editor.org/rfc/rfc2131.txt> | |

## 1. The DHCP failover protocol (draft-ietf-dhc-failover-12)

### What problem it solves, and the stance it takes

- It is "fundamentally impossible for one server to distinguish a network communications failure from the outright failure of the server" it talks to; mistaking one for the other "could easily cause both servers to be handing out the same IP addresses" [FO §3.3].
- The draft considers and rejects majority quorum: "having the only server to which a DHCP client can communicate voluntarily shut itself down seems like something worth avoiding" [FO §3.3]. It is strictly a two-server protocol: "only one level of redundancy through a single secondary server for each primary server" [FO §4.2 item 1].
- Design goal 7: no talking to the partner between DHCPREQUEST and DHCPACK. Updates to the partner are *lazy* (sent after the ACK) [FO §4.1, §3.1.3]. Everything below exists because of this choice: the partner may never hear about an ACK if the sender crashes right after it [FO §3.4.1].

### MCLT: the bound on unilateral lease extensions

- Each lease carries several times: the *actual* lease given to the client, and a *potential expiration time* that the server sends its partner in a BNDUPD and the partner acknowledges (BNDACK) once it is in stable storage [FO §5.2.1, §7.1.5].
- The fundamental rule: "the lease expiration time known to a DHCP client MUST NOT be more than the maximum client lead time greater than the potential expiration time known to a server's partner", i.e. `actual lease interval < acknowledged potential lease interval + MCLT` [FO §5.2.1]. The MCLT "MUST be the same and known to both" servers; the secondary learns it from the primary's CONNECT message [FO §5.2.1].
- A brand-new lease therefore gets only MCLT (acknowledged potential is zero). The server then tells its partner a potential expiration of roughly `now + T1-part-of-actual + desired lease`, so at the next renewal it may give the full desired lease. In the worked example (MCLT 1 h, desired 3 days) the first lease is 1 h, the partner is told 3 days + 1/2 h, and the renewal at T1 gets the full 3 days; the partner "always leads" the client [FO §5.2.1, figure 5.2.1-1].
- A server may offer a client up to MCLT beyond `max(received-potential-expiration-time, acked-potential-expiration-time)`, i.e. it may also use the potential expiration its *partner* sent it. That lets the secondary renew the primary's clients for a full lease after the primary fails [FO §7.1.5].
- ISC DHCP implements the cap directly: if the desired lease exceeds MCLT, the lease is MCLT when `tsfp` (time sent from peer, the potential expiration) has passed, otherwise at most `tsfp - now + MCLT`; it then sets the potential expiration it sends to `now + desired + actual/2` [ISC-src `dhcp.c` L2903-2933]. The man page: MCLT "is the length of time for which a lease may be renewed by either failover peer without contacting the other"; it must be set on the primary and may not be set on the secondary; "something like 3600 is probably reasonable" [ISC-man L655-672].

### How free addresses are split (pool balancing)

- Addresses for *new* clients come from disjoint per-server pools. A free address is owned by one server; once leased it is owned by neither; when it becomes free again it goes back to the primary [FO §5.4]. The primary gives the secondary a share by sending BNDUPD with state BACKUP, after which "the primary MUST NOT use these addresses"; it can take one back with a BNDUPD FREE, which the secondary "MUST reject ... if it has already used that IP address" [FO §5.4].
- The secondary's private pool only needs to cover "the arrival rate of new DHCP clients and the length of expected downtime", not the total client count [FO §4.2 item 2, §10].
- ISC DHCP aims at a fixed 50/50 split of free-state leases, "because no one can predict which server will fail", with tunables `max-lease-misbalance` (default 15 %) and `max-lease-ownership` (default 10 %), rebalancing on a schedule between `min-balance` and `max-balance` (default 60 s and 3600 s) [ISC-man L786-900]. Rebalancing moves leases by BNDUPD, so it only happens while the peers talk.
- Load balancing (which clients each server answers in NORMAL) uses an RFC 3074 hash bucket assignment of the client [FO §5.3]; ISC configures it with `split` or `hba` [ISC-man L674-732]. Load balancing is separate from pool ownership: it decides who *answers*, pool ownership decides who may *allocate* a free address.

### What each state allows

| State | New clients | Renewals | Reuse of an expired/released address for another client | Safe while partner is alive? |
|-------|-------------|----------|---------------------------------------------------------|------------------------------|
| NORMAL | own pool, per load balancing | any client (RENEW/REBIND from any client) [FO §5.5] | only after the partner ACKs the address as free [FO §5.2.2] | yes |
| COMMUNICATIONS-INTERRUPTED | own pool only: primary FREE, secondary BACKUP; load balancing off [FO §9.9.2] | any client, capped at MCLT beyond the latest of acked potential expiration, lease expiration, received potential expiration [FO §9.9.2] | no: needs a BNDACK it cannot get [FO §5.2.2] | yes: "No duplicate IP address allocation can occur while the servers cycle between these states" [FO §9.9] |
| PARTNER-DOWN | own pool at once; partner's free addresses only after MCLT from entering the state [FO §9.4.2] | all leases; MCLT cap optional (only protects against loss of stable storage) [FO §9.4.2] | only MCLT after the max of client expiry, sent, acked and received potential expirations (and never before entry + MCLT) [FO §9.4.2, §7.1.5] | **no**: "If one server is in PARTNER-DOWN state, the other server MUST NOT be operating" [FO §9.4] |
| POTENTIAL-CONFLICT | none: "MUST NOT process any incoming DHCP requests" [FO §9.10.2] | none | none | n/a (reintegration after PARTNER-DOWN) |
| RECOVER, STARTUP | none [FO §9.5.1, §5.9] | none | none | n/a |

Notes on these:

- Renewal in COMMUNICATIONS-INTERRUPTED is allowed "irrespective of whether that lease was given out by the receiving server or not", but because acked potential expirations stop moving, leases converge on `now + MCLT` [FO §9.9.2]. Note that the cap includes the server's *own* last lease-expiration time, so a server can keep renewing a client indefinitely in MCLT steps. That is safe only because the partner never reallocates an address in this state and, in PARTNER-DOWN, waits MCLT after the time the other server went down [FO §5.2.1].
- Getting into PARTNER-DOWN: by operator command, or automatically after a configured *safe period* in COMMUNICATIONS-INTERRUPTED [FO §9.4.2, §10]. "If this transition is completed and the partner is not down, then the possibility of duplicate IP address allocations will exist" [FO §10]. The safe period is meant to give staff time to "either fix the network communications failure between them, or to take one of the servers down"; "Many environments should be able to support safe-periods of several days" [FO §10].
- Reallocation to the *same* client is free: a server "MAY reallocate an IP address in the EXPIRED or RELEASED state to the same client with no restrictions provided it has not sent a BNDUPD message to its partner" [FO §5.2.2].
- The draft does not treat INIT-REBOOT as proof of a valid lease: a client that got its lease from one server during an interruption and reboots onto the other "will get a new IP address", costing an extra address [FO §3.1.2].

### Where duplicates remain possible (stated by the sources)

1. **PARTNER-DOWN while the partner is actually running**: by safe-period expiry or operator mistake [FO §10, §9.4]. ISC's `auto-partner-down` (default 0, disabled) is the safe-period timer; the man page says it "can be dangerous if the partner is in fact operating ... (the two servers will give conflicting bindings)" and should only be used with "a heartbeat cable" between the servers [ISC-man L759-784].
2. **A partner-down server goes down and the other restarts unaware**: "the other server will not know that the first server was in the PARTNER-DOWN state, and may issue addresses previously issued by the other server to different clients" [ISC-man L465-473].
3. **Clients that break RFC 2131**: if a client renews an address it no longer holds, then with the servers apart "one server leases an available address to a new client while the other server receives a renewal from a different client. In this case, both servers lease the same address to different clients for the MCLT time" [FO §3.1.2].
4. Reintegration after PARTNER-DOWN goes through POTENTIAL-CONFLICT, which exists because "the same IP address has been offered and accepted by two different DHCP clients" may have happened; neither server serves until it ends [FO §9.10, §4.2 item 3].

### Clock assumptions

- The draft: "designed to operate between two servers which have time values which differ by an arbitrarily large amount"; implementations MAY require small skew. Every message carries the sender's time, and each side keeps a smoothed delta between the clocks [FO §5.10]. It warns that a server refusing to talk because of skew, combined with a safe period, will go PARTNER-DOWN while the partner is up, which "will almost certainly create problems" [FO §5.10].
- ISC DHCP is such an implementation: a CONNECT or CONNECTACK whose time differs from the local clock by more than 60 s is rejected with "time offset too large" (`FTR_TIMEMISMATCH`) [ISC-src `failover.c` L578-583, L1416-1421]. When deciding whether a peer's EXPIRED is acceptable it allows 65 s, "max clock skew (60) plus some fudge" [ISC-src `failover.c` L6130-6136, L6288-6294]; a comment notes "Times may need to be adjusted based on clock skew!" where peer times are stored unadjusted [ISC-src `failover.c` L5357].
- MCLT and the PARTNER-DOWN waits are durations measured on the waiting server's own clock, against absolute times exchanged between servers (STOS + MCLT, TSFP + MCLT) [ISC-src `failover.c` L6341-6375].

## 2. Kea's HA hook (`libdhcp_ha.so`)

Kea says it "derives major concepts from the DHCP failover protocol but uses its own solutions" and is "not the failover protocol implementation" [Kea, intro]. The biggest difference: **lease updates are synchronous in the active modes**, and there is **no MCLT**.

### Modes

- **load-balancing**: two active servers, each answering the half of clients that RFC 3074 hashes to it. A server that allocates a lease sends it to the partner, and "If the communication with the partner is unsuccessful, the DHCP query is dropped"; the client gets the response only after the partner has the lease [Kea, Supported Configurations]. The address pools **must be split by hand** between the servers using the `HA_server1`/`HA_server2` client classes, "to preclude both servers from allocating the same address to different clients"; "A server only uses the pool fragments owned by the partner when the partner is not running" [Kea, Supported Configurations note; Load-Balancing Configuration, L655-663].
- **hot-standby**: only the primary answers; the standby receives lease updates and takes over all traffic "until the standby considers the primary to be offline". No pool split is needed "because there can be no conflicts in lease allocations by different servers as they do not allocate leases concurrently" [Kea, Supported Configurations; Hot-Standby Configuration].
- **passive-backup**: one active server, any number of backups that just receive lease updates. By default the primary does not wait for backup ACKs; if an update fails "a backup server misses the lease update but the DHCP client is still provisioned" (`wait-backup-ack: true` makes it wait and drop on failure) [Kea, Server States `passive-backup`, L462-477]. If the primary fails, service is lost until an administrator restarts it or configures a backup to serve, as backups "should have accurate or nearly accurate information" [Kea, Supported Configurations].
- Backup servers can be added to load-balancing and hot-standby too; active servers do not wait for their ACKs [Kea, Supported Configurations].

### What happens when the partner is unreachable

- Communication is "interrupted" after `max-response-delay` (default 60 s) without successful contact [Kea, L752-762].
- **load-balancing** first enters **communication-recovery** (unless `delayed-updates-limit` is 0): it keeps answering its own scope only, does not send lease updates and queues up to `delayed-updates-limit` (default 100) of them; past that it falls back to a full database sync on reconnection [Kea, Server States; L839-880]. "If communication does not resume within the time specified, the primary server then transitions to the `partner-down` state" [Kea, Server States `communication-recovery`].
- Partner-down detection: with `max-unacked-clients` > 0, the server looks at DHCP traffic for the partner's scope: a client whose `secs` field exceeds `max-ack-delay` (default 10 s) counts as unacked, and more than `max-unacked-clients` (default 10) unacked clients means the partner is taken as down [Kea, L763-781]. With both servers up but unable to talk, "both servers should transition to the `communication-recovery` state and should never transition to the `partner-down` state ... because all DHCP queries are answered" [Kea, L847-853]. With `max-unacked-clients` 0, losing the control channel alone means partner-down "immediately"; the ARM suggests this only "if the servers are located very close to each other and network partitioning is unlikely" [Kea, L772-781, L829-833].
- **hot-standby primary** never uses the unacked-clients check: once communication is interrupted it goes to partner-down straight away, because the standby answers no queries to observe [Kea-src `ha_service.cc` L1250-1274]. The **standby** uses the unacked-clients check [same].
- **partner-down**: the server serves "all scopes", including the partner's pool fragments, at once; there is no MCLT-style wait [Kea, Server States table; Scope Transition]. Renewals of the partner's clients arrive at T2 by broadcast REBIND, and the survivor "typically extends the lifetime of the lease" [Kea, Scope Transition].
- **terminated** (too much clock skew or too many rejected lease updates): both servers keep answering their usual scopes but exchange neither updates nor heartbeats, "and their lease databases will diverge" until restarted [Kea, Clocks; Server States `terminated`].
- Recovery: the returning server syncs the whole lease database from its partner (state `syncing`, partner's DHCP disabled for up to `sync-timeout`), then `ready`, then both return to normal [Kea, Server States].

### Where duplicates remain possible

Stated by the ARM:

1. Before `communication-recovery` existed (pre-1.9.4), both load-balancing servers "transitioned to the `partner-down` state, which could potentially result in allocations of the same IP addresses ... to different clients by both servers" [Kea, L855-863]. The same holds today whenever both enter partner-down, e.g. `max-unacked-clients: 0` or `delayed-updates-limit: 0` with the servers apart.
2. `max-unacked-clients` set too low "may result in a transition to the `partner-down` state even though the partner is still operating" [Kea, L817-824].
3. Load-balancing without a pool split: both servers allocate from the same pool [Kea, Supported Configurations note].

**Inference** (not stated by the ARM):

4. Partitions that split the *clients* defeat the unacked-clients check. If some clients reach only the standby while the primary is alive and serving others, the standby sees unacked clients and goes partner-down while the primary (already partner-down by `ha_service.cc` L1268-1269) keeps allocating: in hot-standby both then allocate from the *same* pool. The check only proves "the partner is not answering the clients I can see".
5. A lease renewed during communication-recovery sits in the renewing server's queue. If that server then dies, the survivor never learns of the extension, and in partner-down it reclaims the address at the old expiry while the client still holds it. This is exactly the lazy-update crash of [FO §3.4.1], which Kea handles without an MCLT: nothing bounds how far a queued renewal outruns what the partner knows.
6. passive-backup promoted to serve with `wait-backup-ack: false` may lack the primary's last leases.

### Clock assumptions

- "Synchronized clocks are essential for the HA setup to operate reliably"; lease times are shared as absolute values, so with high skew "one server may consider a lease to be expired when it is actually still valid" [Kea, Clocks on Active Servers].
- Skew is estimated from the partner's time in `ha-heartbeat` responses (ignoring transit time): over 30 s logs a warning, over 60 s moves both active servers to `terminated` [Kea, Clocks on Active Servers]. Skew to backup servers is not checked [same].

## 3. RFC 2131 points that the designs rely on

- Lease times on the wire are relative ("As clients and servers may not have synchronized clocks, times are represented in DHCP messages as relative times, to be interpreted with respect to the client's local clock"); for drift between client and server, "the server may return a shorter lease duration to the client than the server commits to its local database" [2131 §3.3].
- The client measures its lease from when it *sent* the DHCPREQUEST [2131 §4.4.5], so transit delay only shortens it.
- T1 (default 0.5 × lease): unicast RENEW to the server that issued the lease; T2 (default 0.875 × lease): broadcast REBIND to any server; at expiry the client "MUST immediately stop any other network processing" [2131 §4.4.5]. Every scheme above depends on clients obeying this [FO §3.1.2].
- A server that has no record of a client sending INIT-REBOOT "MUST remain silent", for "peaceful coexistence of non-communicating DHCP servers on the same wire" [2131 §4.3.2].
- The server commits a binding to persistent storage before it ACKs [2131 §3.1 step 4]; reused addresses SHOULD be probed (e.g. ICMP echo) first [2131 §2.2].

## 4. Side-by-side

| | Failover draft / ISC DHCP | Kea HA (load-balancing, hot-standby) | Shatter today |
|-|---------------------------|--------------------------------------|---------------|
| Servers per pool | exactly 2 | 2 active (+ passive backups) | a cell of N nodes, majority quorum |
| Replication before ACK | no (lazy BNDUPD) | yes, partner must accept | yes, majority commit |
| Unilateral renewal bound | MCLT beyond what the partner acknowledged | none | none (minority refuses everything) |
| New clients during interruption | own half of the free addresses | own scope's pool (load-balancing); primary only (hot-standby) | majority side only |
| Taking over the other side's addresses | PARTNER-DOWN: operator or safe period, then MCLT waits | partner-down: heuristic (unacked clients) or immediate, no wait | never needed: the majority already owns everything |
| Failure detector trusted for safety | yes (PARTNER-DOWN) | yes (partner-down) | no |
| Clock assumption | arbitrary skew in protocol; ISC refuses > 60 s | warn > 30 s, stop HA > 60 s | wall-clock `expires_at` compared across nodes; `Shatter.Cluster.Recovery` uses wall clock |

**Inference**: both products are AP systems with a guard band: MCLT plus split pools in the draft, split pools plus synchronous updates in Kea. In both, ADR 0001 breaks exactly where a server *decides the other is down* and takes over its addresses; ADR 0001 already rules that out for Shatter (#44 "Out of scope"). The part of failover that carries over is the MCLT idea: what one side may promise a client on its own is capped relative to what the other side has durably recorded, so the other side can work out when an address is really free without hearing from it.

## 5. Implications for bounded renewals on a node cut off from its cell's majority

All of this section is **inference**, offered as input to the grilling ticket "How may a node cut off from its cell's majority renew leases?".

Setting: Shatter's majority side keeps allocating (unlike a failover pair in COMMUNICATIONS-INTERRUPTED, which reallocates nothing). The cut-off node cannot write to the replicated tables, and when the partition heals it throws its copy away and reloads from the majority (README "Clustering and partitions"). So anything it grants on its own is lost on heal unless kept elsewhere.

1. **Bound relative to the committed record, not the node's own grants.** Failover can chain renewals in MCLT steps during COMMUNICATIONS-INTERRUPTED only because the partner reallocates nothing until the renewer is *down* plus MCLT [FO §5.2.1, §9.9.2]. Shatter's majority never learns that a minority node is down, so chaining is unsafe. The rule that keeps ADR 0001: a cut-off node may extend a lease only to `committed_reclaim_time + B`, where `committed_reclaim_time` is the expiry (or potential expiry, see 3) in its last replicated copy, and `B` is a cell-wide constant analogous to MCLT. A client can therefore be carried at most `B` past what the majority knows, whatever the partition's length.
2. **The majority's side of the contract: never reuse an address before `committed_reclaim_time + B + ε`** (ε = clock-skew allowance, see 6). The reaper and the allocator's "lapsed lease" check need this grace, and it must also cover **RELEASE and DECLINE**: otherwise a client releases on the majority side, the address is reused, and an INIT-REBOOT or REQUEST from that same client reaches a cut-off node whose stale copy still says it is bound. Failover has the same rule: an EXPIRED or RELEASED address goes to another client only after the partner ACKs it, or MCLT after expiry in PARTNER-DOWN [FO §5.2.2, §9.4.2].
3. **Make the grace unconditional, or make the exception provable.** Failover only pays the MCLT wait in PARTNER-DOWN; in NORMAL a partner BNDACK proves nobody else extended the lease [FO §5.2.2]. Shatter has no failure detector that ADR 0001 can rely on, so the simple safe design applies the grace to every reclaim; the cost is `B` (plus any lead) of pool headroom per freed address, the trade-off in [FO §5.15]. A possible optimisation for the grilling: reclaim early only when every replica of the cell was connected from the lease's last committed write until now (no node could have acted alone). That is the Shatter analogue of the partner's ACK, and it needs care around the instant a partition starts.
4. **Optionally commit a lead, as the draft's potential expiration does.** If every normal ACK also commits `reclaim_after = expiry + lead` (the draft uses roughly half a lease [FO §5.2.1]; ISC uses `desired + actual/2` [ISC-src `dhcp.c` L2918-2933]), a cut-off node can give a client its full lease at the first renewal instead of a short one. The price is that freed addresses stay out of the pool for `lead + B` after expiry. Without a lead, a cut-off node can only offer `committed_expiry + B - now`, which shrinks as the partition goes on.
5. **Renew only the client the committed record binds to the address, and only while that lease is unexpired in the node's view.** That matches the draft's reliance on clients "to only send in a RENEW or REBINDING if the lease is valid" [FO §3.1.2] and RFC 2131 §4.4.5. INIT-REBOOT for the same MAC/client-id and address is covered by the same identity check, though the draft does not treat INIT-REBOOT as proof of a lease [FO §3.1.2]. No new allocations, and no reuse to a different client, both of which would need the reserved-slice design still listed as "not yet specified" on #44. Several minority partitions renewing the same client are harmless: same client, same address, each bounded by the same committed value.
6. **Clocks.** Shatter already stores `expires_at` as a wall-clock `DateTime` written by whichever node granted the lease and compared by every other node (`Shatter.Lease.active?/2`, `Shatter.Allocator`), so cross-node skew already matters today; the bound makes it safety-relevant. Options the sources show: refuse to operate (ISC: no connection over 60 s), stop coordinating (Kea: `terminated` over 60 s, which for Shatter would mean the cut-off node stops renewing), or exchange time deltas [FO §5.10]. A design that keeps ADR 0001 needs a bound ε on skew between nodes of a cell, folded into the majority's reclaim time (`+ B + ε`) and enforced by a check that stops minority renewals when skew is unknown or too large. Clients are fine: wire times are relative and start when the client sends [2131 §3.3, §4.4.5]; the server may also shave a little off what it tells the client.
7. **Persistence on the cut-off node.** Because the bound is a function of the replicated record only, a cut-off node that crashes and restarts while still cut off cannot exceed it by renewing again, so safety does not require it to persist its own grants (RFC 2131's commit-before-ACK [2131 §3.1] then holds only for the replicated record). After heal the minority's extensions are lost with its reloaded copy; the client renews at its next T1, so the majority must accept a renewal from the *same* client for an address whose committed lease has lapsed but is still inside its grace (as [FO §5.2.2] allows) rather than NAK it.
8. **Which node sees the renewal.** At T1 a client unicasts RENEW to the server identifier of its last ACK (Shatter sends each node's own `server_ip` as option 54), and at T2 it broadcasts REBIND [2131 §4.4.5]. So clients last served by a now-cut-off node hit that node first; if the node stays silent they fall back to REBIND at T2, which reaches the majority only if their relay path does. Shatter sends no T1/T2 options today, so clients use 0.5 and 0.875 of the lease; with B shorter than the lease, a cut-off node's grants are short and the next renewal comes at half of it, the load effect [FO §5.15.1] describes.
9. **Sizing B.** The draft's guidance carries over [FO §5.15]: small B frees addresses sooner and makes leases granted during a partition short (more renewal load on the cut-off node); large B keeps freed addresses out of the pool longer. ISC's suggested 3600 s [ISC-man L668-670] is a sensible starting point to argue from. Unlike failover, B never gates *new* allocations on the majority side, only reuse of addresses that were bound.

## Open questions for the grilling

- Unconditional grace, or the "all replicas connected since the last write" optimisation of point 3?
- Commit a lead (point 4) or accept short leases from a cut-off node?
- How is clock skew between a cell's nodes measured and bounded, and what does a node do when it cannot tell (point 6)?
- Should the cut-off node keep a local journal of its grants for audit or to replay after heal, given safety does not need it (point 7)?

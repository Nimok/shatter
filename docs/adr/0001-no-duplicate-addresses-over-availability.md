# Never hand one address to two clients, even at the cost of availability

Shatter is meant to be usable by a tier-1 provider, where two subscribers on one address is a customer-facing incident, while a new client waiting through a partition only retries. So every high-availability mechanism must keep the rule that an address is never held by two clients at once; availability is added only where that rule still holds (for example bounded lease renewals during a partition), never by letting both sides of a partition allocate freely.

## Considered Options

- **Availability first, as in ISC DHCP failover's partner-down state or a two-server load-balancing pair**: both sides keep allocating and conflicts are resolved afterwards. Rejected: a split brain where each side believes the other is down hands out duplicates, and it limits a pool to two servers.

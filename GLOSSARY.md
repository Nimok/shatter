# Shatter

A distributed DHCPv4 server. These terms describe how a deployment is divided so that it stays available when parts of it fail.

## Language

### Deployment

**Cell**:
An independent Shatter cluster with its own quorum, which owns a set of pools. Cells share no runtime state; a cell may sit in one site or span several.
_Avoid_: Shard, region, site, cluster (when the unit of ownership is meant)

**Witness**:
A node of a cell that holds replicas and counts towards the cell's majority but serves no DHCP.
_Avoid_: Arbiter, tie-breaker

**Control plane**:
What defines the cells and which cell owns each pool, and gives each cell its configuration. It is never on the path of a DHCP request.
_Avoid_: Management plane, orchestrator

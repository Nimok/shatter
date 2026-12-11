#!/bin/sh
# udhcpc calls this on every state change. It makes the leased address the
# client's only IPv4 address (dropping the one Docker assigned), sets the
# default route (the LAN's router) and DNS from the lease, and logs it.
echo "$(date +%T) $HOSTNAME: $1 ip=$ip/$mask router=$router dns=$dns lease=${lease}s server=$serverid"
case "$1" in
  bound | renew)
    ip -4 addr flush dev "$interface"
    ip addr add "$ip/$mask" dev "$interface"
    [ -n "$router" ] && ip route replace default via "${router%% *}" dev "$interface"
    : > /etc/resolv.conf
    for d in $dns; do echo "nameserver $d" >> /etc/resolv.conf; done ;;
  deconfig | leasefail | nak)
    ip -4 addr flush dev "$interface" ;;
esac
exit 0

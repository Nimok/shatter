#!/bin/sh
# udhcpc runs this on every state change. It prints the event and adds the
# leased address to the interface, so udhcpc can send its unicast renewals.
echo "udhcpc-hook: $1 ip=$ip mask=$subnet router=$router dns=$dns lease=$lease serverid=$serverid"
case "$1" in
  bound | renew)
    [ -f /tmp/leased ] && ip addr del "$(cat /tmp/leased)" dev "$interface" 2>/dev/null
    ip addr add "$ip/$mask" dev "$interface" && echo "$ip/$mask" > /tmp/leased ;;
  deconfig | leasefail | nak)
    [ -f /tmp/leased ] && ip addr del "$(cat /tmp/leased)" dev "$interface" 2>/dev/null && rm -f /tmp/leased ;;
esac
exit 0

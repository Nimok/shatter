#!/bin/sh
# A LAN's router: relays the LAN's DHCP to one Shatter node (dhcp-helper sets
# giaddr to LAN_IP) and routes the LAN to the core network and, NATed, to the
# internet, and to the other LANs. Env: LAN_IP, CORE_IP, CORE_GW, NODE.
set -e
iface() { ip -o -4 addr show | awk -v a="$1/" 'index($4, a) == 1 { print $2 }'; }
lan=$(iface "$LAN_IP")
core=$(iface "$CORE_IP")
ip route replace default via "$CORE_GW" dev "$core"
# The other LANs, via their routers (router n is 10.88.0.2n on core).
for n in 1 2 3; do
  [ "${LAN_IP%.*}" = "10.88.$n" ] || ip route replace "10.88.$n.0/24" via "10.88.0.2$n" dev "$core"
done
iptables -t nat -A POSTROUTING -o "$core" ! -d 10.88.0.0/16 -j MASQUERADE
echo "router $LAN_IP: relaying DHCP from $lan to $NODE via $core"
exec dhcp-helper -n -d -s "$NODE" -i "$lan"

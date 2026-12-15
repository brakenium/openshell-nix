"""Independent complement check for lib/public-ips.nix (Python stdlib only)."""
import ipaddress
import json
import sys

EXCLUDED = [
    "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
    "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24",
    "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24",
    "203.0.113.0/24", "224.0.0.0/4", "240.0.0.0/4",
]
MAX = 2**32 - 1

def bounds(cidr):
    net = ipaddress.ip_network(cidr)
    return int(net.network_address), int(net.broadcast_address)

merged = []
for start, end in sorted(bounds(c) for c in EXCLUDED):
    if merged and start <= merged[-1][1] + 1:
        merged[-1] = (merged[-1][0], max(merged[-1][1], end))
    else:
        merged.append((start, end))

ranges = []
cur = 0
for start, end in merged:
    if cur < start:
        ranges.append((cur, start - 1))
    cur = max(cur, end + 1)
if cur <= MAX:
    ranges.append((cur, MAX))

expected = [
    str(net)
    for start, end in ranges
    for net in ipaddress.summarize_address_range(
        ipaddress.IPv4Address(start), ipaddress.IPv4Address(end)
    )
]

with open(sys.argv[1]) as f:
    actual = json.load(f)
assert actual == expected, f"public IPv4 complement mismatch: {actual} != {expected}"
assert all(ipaddress.ip_network(c).prefixlen <= 32 for c in actual)
print(f"{len(actual)} public IPv4 ranges verified against an independent complement")

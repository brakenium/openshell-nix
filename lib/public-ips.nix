{ lib }:

# Public IPv4 unicast ranges = complement of the special-use ranges below.
# Exclusions are transcribed from upstream v0.1.12:
#   crates/openshell-core/src/net.rs        (is_internal_v4 / NON_HARD_INTERNAL_V4_NETS)
#   crates/openshell-prover/src/containment/ip.rs (HARD_V4 / INTERNAL_V4)
# 0.0.0.0/8, 224.0.0.0/4 and 240.0.0.0/4 are added: "this network",
# multicast and reserved are not public unicast destinations either.
#
# vetted static Nix value, recomputed by range subtraction below.
# Ceiling: IANA/IETF can allocate new special-use ranges; the list does not
# refresh itself. Refresh path: update `excluded` (or replace with an IANA
# special-purpose registry feed) and rerun `nix flake check`.
let
  inherit (lib)
    foldl'
    head
    tail
    elemAt
    ;
  max = a: b: if a > b then a else b;

  excluded = [
    "0.0.0.0/8"
    "10.0.0.0/8"
    "100.64.0.0/10"
    "127.0.0.0/8"
    "169.254.0.0/16"
    "172.16.0.0/12"
    "192.0.0.0/24"
    "192.0.2.0/24"
    "192.168.0.0/16"
    "198.18.0.0/15"
    "198.51.100.0/24"
    "203.0.113.0/24"
    "224.0.0.0/4"
    "240.0.0.0/4"
  ];

  maxInt = 4294967295;
  pow2 = n: if n == 0 then 1 else 2 * pow2 (n - 1);

  ipToInt = s: foldl' (acc: part: acc * 256 + lib.toInt part) 0 (lib.splitString "." s);

  intToIp =
    n:
    let
      byte =
        shift:
        let
          v = n / shift;
        in
        v - (v / 256) * 256;
    in
    "${toString (byte 16777216)}.${toString (byte 65536)}.${toString (byte 256)}.${toString (byte 1)}";

  bounds =
    cidr:
    let
      parts = lib.splitString "/" cidr;
      size = pow2 (32 - lib.toInt (elemAt parts 1));
      start = ipToInt (head parts);
    in
    {
      inherit start;
      end = start + size - 1;
    };

  # Merge overlapping/adjacent exclusions so subtraction is a single pass.
  merge = foldl' (
    acc: r:
    if acc == [ ] then
      [ r ]
    else
      let
        last = head (lib.reverseList acc);
      in
      if r.start <= last.end + 1 then
        lib.init acc
        ++ [
          {
            inherit (last) start;
            end = max last.end r.end;
          }
        ]
      else
        acc ++ [ r ]
  ) [ ] (lib.sort (a: b: a.start < b.start) (map bounds excluded));

  subtract =
    ranges:
    let
      go =
        cur: xs:
        if cur > maxInt then
          [ ]
        else if xs == [ ] then
          [
            {
              start = cur;
              end = maxInt;
            }
          ]
        else
          let
            r = head xs;
          in
          lib.optional (cur < r.start) {
            start = cur;
            end = r.start - 1;
          }
          ++ go (max cur (r.end + 1)) (tail xs);
    in
    lib.filter (r: r.start <= r.end) (go 0 ranges);

  # Largest aligned CIDR block starting at `start` that stays inside `end`.
  block =
    start: end:
    let
      fits =
        k:
        let
          size = pow2 (32 - k);
        in
        (start - (start / size) * size == 0) && (start + size - 1 <= end);
      k = lib.findFirst fits 32 (lib.range 0 32);
    in
    k;

  toCidrs =
    start: end:
    if start > end then
      [ ]
    else
      let
        k = block start end;
      in
      [ "${intToIp start}/${toString k}" ] ++ toCidrs (start + pow2 (32 - k)) end;
in
lib.concatMap (r: toCidrs r.start r.end) (subtract merge)

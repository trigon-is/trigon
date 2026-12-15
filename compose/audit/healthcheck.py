"""Healthcheck for the Trigon `--audit` gateway (compose `healthcheck:`).

The agent only starts once this passes (`depends_on: service_healthy`), so it
must cover every path the agent's egress takes (fail closed, NFR-5):
  1. the transparent TCP listener accepts a connection;
  2. the DNS listener answers a query — and the answer comes from the audit
     addon, which proves the addon is loaded and seeing DNS. A listener without
     the addon would resolve the agent's lookups unlogged.

The query is a TXT lookup for HEALTHCHECK_QNAME, which the addon answers itself
with HEALTHCHECK_TXT. It never leaves the gateway, so it is not egress and the
addon does not log it (one query every 2s would otherwise flood the log).

Stdlib only; runs as uid 0 inside the sidecar, which the nat rules exempt, so
it talks to the listeners directly. Exit 0 = healthy.
"""
import os
import socket
import struct
import sys

MITM_PORT = int(os.environ.get("MITM_PORT", "8080"))
DNS_PORT = int(os.environ.get("DNS_PORT", "5353"))
# Must match compose/audit/audit_addon.py.
HEALTHCHECK_QNAME = "trigon-healthcheck.invalid"
HEALTHCHECK_TXT = "trigon-audit-ok"
TYPE_TXT = 16


def dns_query(qid: int, name: str, qtype: int) -> bytes:
    """A minimal DNS query message (one question, class IN, RD set)."""
    header = struct.pack("!HHHHHH", qid, 0x0100, 1, 0, 0, 0)
    qname = b"".join(bytes([len(l)]) + l.encode("ascii") for l in name.split(".")) + b"\x00"
    return header + qname + struct.pack("!HH", qtype, 1)


def answered_by_addon(reply: bytes, qid: int) -> bool:
    """True if reply is a NOERROR answer to qid carrying the addon's marker."""
    if len(reply) < 12:
        return False
    rid, flags, _qd, ancount = struct.unpack_from("!HHHH", reply)
    is_response = flags & 0x8000
    rcode = flags & 0x000F
    return (rid == qid and is_response and rcode == 0 and ancount >= 1
            and HEALTHCHECK_TXT.encode("ascii") in reply)


def main() -> int:
    try:
        socket.create_connection(("127.0.0.1", MITM_PORT), 2).close()
    except OSError as exc:
        print("transparent listener :%d: %s" % (MITM_PORT, exc))
        return 1
    qid = int.from_bytes(os.urandom(2), "big")
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.settimeout(2)
            s.connect(("127.0.0.1", DNS_PORT))
            s.send(dns_query(qid, HEALTHCHECK_QNAME, TYPE_TXT))
            reply = s.recv(4096)
    except OSError as exc:
        print("DNS listener 127.0.0.1:%d: %s" % (DNS_PORT, exc))
        return 1
    if not answered_by_addon(reply, qid):
        print("DNS listener answered, but not with the audit addon's marker")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

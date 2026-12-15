"""mitmproxy addon — Trigon `--audit` network audit log.

Runs inside the `audit-gw` sidecar (see docs/audit-design.md §4 C2). Emits one
JSON Lines record per observed connection/flow to $AUDIT_LOG_FILE.

Two depth modes, selected by $AUDIT_DECRYPT:
  - "0" (default, destination-only): every connection is *passed through* opaque
    (`ignore_hosts=.*`), so mitmproxy never decrypts. `show_ignored_hosts` keeps
    the relayed stream visible as a raw TCP flow — without it mitmproxy fires no
    hooks at all for ignored connections and nothing would be logged. We read
    the SNI from the still-plaintext ClientHello and count bytes per direction.
    Record `mode="metadata"` (host/port + bytes only).
  - "1" (--audit-decrypt): :80/:443 flows whose client trusts the session CA
    are intercepted (other ports pass through as in destination-only mode);
    record `mode="decrypted"` adds method / redacted path / status.
    A client that refuses the MITM (cert pinning, or no trust in the CA) fails
    its TLS handshake; that attempt is logged with an `error` and a `policy`,
    then the decrypt-failure policy (D2) applies to the destination:
      * pass-through-SNI (default): later connections to that host:port are
        tunnelled opaque and logged by destination, as in destination-only mode.
        The refused connection itself is lost; a client that retries recovers.
      * fail-closed ($AUDIT_DECRYPT_FAIL_CLOSED="1"): every such connection
        keeps failing (and is logged).

Every TCP connection reaches the addon, whatever its port; the gateway's
filter rules REJECT the rest (UDP incl. QUIC, ICMP, IPv6, other protocols).
DNS (udp/tcp :53 to any resolver) is redirected to mitmproxy's dns-mode
listener; each query becomes one `type="dns"` record (qname, qtype, and the
rcode + answer IPs when mitmproxy resolved it itself), written when the query
arrives, before anything is forwarded. Query names can carry data (DNS
tunnelling) — that is why they are logged in full.
At shutdown the addon reads those REJECT counters and appends one
`type="blocked"` record, so the log also says how much was refused.

Redaction (NFR-1): never records bodies, `Authorization` /
`Proxy-Authorization` headers, API keys, or query-string tokens. The request
path is stored with its query string stripped.

The sidecar runs as uid 0 with cap_drop:ALL + NET_ADMIN + DAC_OVERRIDE; the
DAC_OVERRIDE is what lets root write this log/CA into the host-owned bind mount.

Hash chain (schema v2, docs/audit-design.md §5.4): every record carries
`prev`, the sha256 of the previous line exactly as written (GENESIS for the
first). Editing, deleting or reordering a line breaks the chain; the hash of
the last line (the head) is printed by trigon-up.sh at session end so tail
truncation can be checked too. `lib/audit_summary.py` verifies the chain.

The record *schema* (v2) is the stable contract that `lib/audit_summary.py`
and the tests depend on.
"""
from __future__ import annotations  # defer annotations so the module imports

import hashlib
import ipaddress
import json
import os
import re
import subprocess
import threading
import time

try:  # mitmproxy is only present inside the sidecar; guarded so host tests can
    from mitmproxy import ctx, dns, http, tcp  # import the pure helpers below.
    from mitmproxy.proxy.layers.tls import parse_client_hello
except ImportError:  # pragma: no cover
    ctx = dns = http = tcp = parse_client_hello = None  # type: ignore

SCHEMA_VERSION = 2
# `prev` of the first record in a log. Must match lib/audit_summary.py.
GENESIS = "0" * 64
# Stop looking for a ClientHello after this many client bytes (not TLS, or junk).
MAX_HELLO_BYTES = 16384
# Decrypt mode intercepts only :80/:443. Other ports (SSH, SMTP, databases) are
# passed through: mitmproxy matches ignore_hosts against "host:port", and a
# server-speaks-first protocol would stall waiting for an HTTP/TLS client.
NOT_HTTP_PORTS = r":(?!(?:80|443)$)\d+$"


def passthrough_pattern(host: str, port: int) -> str:
    """An ignore_hosts regex for exactly host:port.

    mitmproxy matches ignore_hosts against the destination address and the
    ClientHello's SNI, each as "host:port", so the pattern catches the next
    connection to that host whichever of the two names it.
    """
    return "^%s:%d$" % (re.escape(host), port)


# The filter rules entrypoint.sh tags with a `trigon-blocked:<name>` comment.
BLOCKED_COMMENT = re.compile(r"/\* trigon-blocked:([a-z0-9]+) \*/")
BLOCKED_LISTINGS = (
    ["iptables", "-w", "-n", "-v", "-x", "-L", "TRIGON_EGRESS"],
    ["ip6tables", "-w", "-n", "-v", "-x", "-L", "TRIGON_EGRESS"],
)
# The gateway healthcheck (compose/audit/healthcheck.py) asks for this TXT
# record; the addon answers it itself, so a healthy gateway proves the addon is
# loaded and seeing DNS. The answer never leaves the gateway — not egress, not
# logged — whoever asks.
HEALTHCHECK_QNAME = "trigon-healthcheck.invalid"
HEALTHCHECK_TXT = "trigon-audit-ok"
DNS_TYPES = {1: "A", 2: "NS", 5: "CNAME", 6: "SOA", 12: "PTR", 15: "MX", 16: "TXT",
             28: "AAAA", 33: "SRV", 64: "SVCB", 65: "HTTPS", 255: "ANY"}
DNS_RCODES = {0: "NOERROR", 1: "FORMERR", 2: "SERVFAIL", 3: "NXDOMAIN",
              4: "NOTIMP", 5: "REFUSED"}
TYPE_A, TYPE_TXT, TYPE_AAAA = 1, 16, 28


def _iso_now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + \
        ".%03dZ" % (int(time.time() * 1000) % 1000)


def _strip_query(path: str) -> str:
    """Drop the query string — it can carry tokens/keys (NFR-1)."""
    return path.split("?", 1)[0] if path else path


def line_hash(line: str) -> str:
    """sha256 of one log line as written (without its newline)."""
    return hashlib.sha256(line.encode("utf-8")).hexdigest()


def chain_line(record: dict, prev: str) -> str:
    """Serialize a record as a v2 log line linked to the previous line's hash."""
    record["v"] = SCHEMA_VERSION
    record["prev"] = prev
    # ensure_ascii (the default) keeps lines pure ASCII, so the bytes hashed
    # here are the bytes on disk whatever the host's locale.
    return json.dumps(record, separators=(",", ":"), sort_keys=True)


def tail_hash(path: str) -> str:
    """Hash of the last complete line in an existing log, or GENESIS.

    mitmproxy re-instantiates the addon when the script is reloaded; resuming
    from the file keeps the chain unbroken across that reload.
    """
    try:
        with open(path, "rb") as fh:
            data = fh.read()
    except FileNotFoundError:
        return GENESIS
    lines = data.decode("utf-8").split("\n")
    complete = [l for l in lines[:-1] if l]   # lines[-1]: after the last \n
    return line_hash(complete[-1]) if complete else GENESIS


def parse_blocked(listing: str) -> dict:
    """REJECT counters from `iptables -n -v -x -L` output, by comment name.

    Returns {name: {"packets": n, "bytes": n}} for every rule tagged
    `trigon-blocked:<name>`; other rules and header lines are ignored.
    """
    counters = {}
    for line in listing.splitlines():
        m = BLOCKED_COMMENT.search(line)
        fields = line.split()
        if not m or len(fields) < 2:
            continue
        try:
            packets, nbytes = int(fields[0]), int(fields[1])
        except ValueError:
            continue
        entry = counters.setdefault(m.group(1), {"packets": 0, "bytes": 0})
        entry["packets"] += packets
        entry["bytes"] += nbytes
    return counters


def blocked_record(run=subprocess.run) -> dict:
    """The "blocked" record: REJECT counters from both address families.

    A listing that can't be read is reported in `error` rather than silently
    giving zeros — zero would read as "nothing was blocked".
    """
    counters, errors = {}, []
    for cmd in BLOCKED_LISTINGS:
        try:
            res = run(cmd, capture_output=True, text=True, timeout=5)
        except (OSError, subprocess.SubprocessError) as exc:
            errors.append("%s: %s" % (cmd[0], exc))
            continue
        if res.returncode != 0:
            errors.append("%s: exit %d %s" % (cmd[0], res.returncode, (res.stderr or "").strip()))
            continue
        counters.update(parse_blocked(res.stdout))
    record = {"ts": _iso_now(), "type": "blocked", "blocked": counters}
    if errors:
        record["error"] = "; ".join(errors)
    return record


def dns_type_name(qtype: int) -> str:
    return DNS_TYPES.get(qtype, "TYPE%d" % qtype)   # RFC 3597 style otherwise


def answer_ips(answers) -> list:
    """The A/AAAA addresses in a list of resource records (others skipped)."""
    ips = []
    for rr in answers or []:
        if rr.type == TYPE_A and len(rr.data) == 4:
            ips.append(str(ipaddress.IPv4Address(rr.data)))
        elif rr.type == TYPE_AAAA and len(rr.data) == 16:
            ips.append(str(ipaddress.IPv6Address(rr.data)))
    return ips


def is_healthcheck(request) -> bool:
    """The healthcheck's own query (exact name and type, one question)."""
    qs = request.questions
    return len(qs) == 1 and qs[0].name == HEALTHCHECK_QNAME and qs[0].type == TYPE_TXT


def dns_record(flow) -> dict:
    """One `type="dns"` record for a query, as known when it arrives.

    By then mitmproxy's resolver has answered A/AAAA itself (rcode + answer
    IPs, or `error`); other types are about to be forwarded to `upstream`.
    Every question is kept — a query can carry more than one. `bytes_out` is
    the query's wire size: data can hide outside the name, in a forwarded
    query's other sections, and an oversized query shows up there.
    """
    req = flow.request
    questions = req.questions
    record = {
        "ts": _iso_now(),
        "type": "dns",
        "transport": getattr(flow.client_conn, "transport_protocol", "") or "",
        "qname": questions[0].name if questions else "",
        "qtype": dns_type_name(questions[0].type) if questions else "",
    }
    if len(questions) > 1:
        record["questions"] = [{"qname": q.name, "qtype": dns_type_name(q.type)}
                               for q in questions]
    if req.op_code:
        record["opcode"] = req.op_code
    try:
        record["bytes_out"] = len(req.packed)
    except Exception:   # an unpackable message still gets its record
        record["bytes_out"] = 0
    if flow.error:
        record["error"] = flow.error.msg
    elif flow.response:
        code = flow.response.response_code
        record["rcode"] = DNS_RCODES.get(code, "RCODE%d" % code)
        record["answers"] = answer_ips(flow.response.answers)
    else:
        addr = flow.server_conn.address
        record["upstream"] = "%s:%s" % addr if addr else ""
    return record


class AuditLogger:
    def __init__(self) -> None:
        self.log_path = os.environ.get("AUDIT_LOG_FILE", "/audit-log/session.jsonl")
        self.decrypt = os.environ.get("AUDIT_DECRYPT", "0") == "1"
        self.fail_closed = os.environ.get("AUDIT_DECRYPT_FAIL_CLOSED", "0") == "1"
        self._lock = threading.Lock()
        self._fh = None
        self._prev = GENESIS   # hash of the last line written (chain head)
        # Per raw-TCP flow id: SNI + running byte counts (contents are dropped).
        self._conns = {}
        # Upstream connects started but not yet established/failed, by server id.
        self._pending = {}
        # Decrypt mode, pass-through-SNI: patterns for the host:ports whose
        # client refused the MITM; their later connections tunnel opaque (D2).
        self._passthrough = set()

    def _ignore_hosts(self) -> list:
        if not self.decrypt:
            return [".*"]
        return [NOT_HTTP_PORTS] + sorted(self._passthrough)

    # ── lifecycle ────────────────────────────────────────────────────────────
    def running(self) -> None:
        # Destination-only: tunnel everything opaque. Decrypt: only non-HTTP
        # ports (and refused hosts, later). Either way show_ignored_hosts keeps
        # the tunnelled flows observable (tcp_* hooks), so each is still logged.
        ctx.options.update(ignore_hosts=self._ignore_hosts(), show_ignored_hosts=True)
        os.makedirs(os.path.dirname(self.log_path), exist_ok=True)
        self._prev = tail_hash(self.log_path)
        # Line-buffered append so records survive an abrupt container stop.
        self._fh = open(self.log_path, "a", buffering=1, encoding="utf-8")
        ctx.log.info(
            "trigon-audit: logging to %s (mode=%s)"
            % (self.log_path, "decrypted" if self.decrypt else "metadata")
        )

    def done(self) -> None:
        if self._fh:
            # Connections still open at shutdown would otherwise go unrecorded.
            for state in list(self._conns.values()):
                self._emit_tcp(state["flow"])
            for server in list(self._pending.values()):
                self._emit_attempt(server, "unresolved at shutdown")
            # Last line: what the filter refused. Counters are cumulative, so on
            # an addon reload this is a snapshot and the final one supersedes it.
            self._emit(blocked_record())
            self._fh.flush()
            self._fh.close()

    def _emit(self, record: dict) -> None:
        # Serialize, link and write under one lock so concurrent hooks can't
        # interleave and fork the chain.
        with self._lock:
            line = chain_line(record, self._prev)
            self._fh.write(line + "\n")
            self._prev = line_hash(line)

    # ── intercepted HTTP (decrypt path only) ─────────────────────────────────
    def response(self, flow: http.HTTPFlow) -> None:
        req = flow.request
        self._emit({
            "ts": _iso_now(),
            "mode": "decrypted",
            "dst_host": req.pretty_host or "",
            "dst_ip": flow.server_conn.peername[0] if flow.server_conn.peername else "",
            "dst_port": req.port,
            "bytes_out": len(req.raw_content or b""),
            "bytes_in": len(flow.response.raw_content or b"") if flow.response else 0,
            "method": req.method,
            "path": _strip_query(req.path),
            "status": flow.response.status_code if flow.response else 0,
        })

    def error(self, flow: http.HTTPFlow) -> None:
        # An intercepted flow that errored (e.g. handshake refused). Still record
        # the destination so completeness holds; content stays unknown.
        req = getattr(flow, "request", None)
        if req is None:
            return
        self._emit({
            "ts": _iso_now(),
            "mode": "metadata",
            "dst_host": req.pretty_host or "",
            "dst_ip": "",
            "dst_port": req.port,
            "bytes_out": 0,
            "bytes_in": 0,
        })

    # ── DNS (the dns-mode listener all agent :53 traffic is redirected to) ───
    # mitmproxy's own DnsResolver addon runs before this one, so A/AAAA queries
    # are already answered here; other types are forwarded after this hook
    # returns. Logging here, not at the response, means a forwarded query that
    # never gets an answer — or that reuses an earlier query's id — is logged
    # all the same. One record per query message, retransmissions included.
    def dns_request(self, flow) -> None:
        if is_healthcheck(flow.request):
            txt = HEALTHCHECK_TXT.encode("ascii")
            flow.error = None
            flow.response = flow.request.succeed([dns.ResourceRecord(
                HEALTHCHECK_QNAME, TYPE_TXT, 1, 0, bytes([len(txt)]) + txt)])
            return
        self._emit(dns_record(flow))

    # ── passthrough / raw TCP (destination-only, or non-HTTP decrypt flows) ───
    def _state(self, flow: tcp.TCPFlow) -> dict:
        return self._conns.setdefault(flow.id, {
            "flow": flow, "sni": "", "hello": b"", "out": 0, "in": 0,
        })

    def tcp_start(self, flow: tcp.TCPFlow) -> None:
        self._state(flow)

    def tcp_message(self, flow: tcp.TCPFlow) -> None:
        state = self._state(flow)
        msg = flow.messages[-1]
        if msg.from_client:
            state["out"] += len(msg.content)
            if state["hello"] is not None:
                # The ClientHello is plaintext even when we do not decrypt.
                state["hello"] += msg.content
                try:
                    hello = parse_client_hello(state["hello"])
                except ValueError:
                    hello, state["hello"] = None, None   # not TLS
                if hello is not None:
                    state["sni"], state["hello"] = hello.sni or "", None
                elif state["hello"] and len(state["hello"]) > MAX_HELLO_BYTES:
                    state["hello"] = None
        else:
            state["in"] += len(msg.content)
        # Counted; do not accumulate the relayed payload (memory + NFR-1). The
        # newest message stays: mitmproxy's own dumper reads messages[-1].
        del flow.messages[:-1]

    def _emit_tcp(self, flow: tcp.TCPFlow) -> None:
        state = self._conns.pop(flow.id, None)
        if state is None:
            return
        addr = flow.server_conn.address or ("", 0)
        peer = flow.server_conn.peername
        self._emit({
            "ts": _iso_now(),
            "mode": "metadata",
            "dst_host": state["sni"] or flow.client_conn.sni or addr[0] or "",
            "dst_ip": peer[0] if peer else "",
            "dst_port": addr[1],
            "bytes_out": state["out"],
            "bytes_in": state["in"],
        })

    def tcp_end(self, flow: tcp.TCPFlow) -> None:
        self._emit_tcp(flow)

    def tcp_error(self, flow: tcp.TCPFlow) -> None:
        # Only raised for a failed upstream connect — server_connect_error logs it.
        self._conns.pop(flow.id, None)

    # ── failed connection attempts (both modes) ──────────────────────────────
    # No flow exists when the upstream connect fails — or is still hanging when
    # the session ends — but the attempt is still egress: record where it was
    # headed. Attempts are tracked from the moment mitmproxy starts connecting.
    def server_connect(self, data) -> None:
        if data.server.error:
            # Refused by mitmproxy before any packet left (its self-connect
            # guard, e.g. the healthcheck probing the listener): not egress.
            return
        self._pending[data.server.id] = data.server

    def server_connected(self, data) -> None:
        self._pending.pop(data.server.id, None)   # the flow hooks log it

    def server_connect_error(self, data) -> None:
        self._emit_attempt(data.server, data.server.error or "connect failed")

    def _emit_attempt(self, server, error: str) -> None:
        if self._pending.pop(server.id, None) is None:
            return
        addr = server.address or ("", 0)
        try:
            ipaddress.ip_address(addr[0])
            dst_ip = addr[0]
        except ValueError:
            dst_ip = ""
        self._emit({
            "ts": _iso_now(),
            "mode": "metadata",
            "dst_host": server.sni or addr[0] or "",
            "dst_ip": dst_ip,
            "dst_port": addr[1],
            "bytes_out": 0,
            "bytes_in": 0,
            "error": error,
        })

    # ── decrypt refused by the client (decrypt mode only; D2, NFR-10) ────────
    # A client that rejects the session CA aborts the TLS handshake. No flow
    # exists, but mitmproxy has typically connected upstream already, so this
    # is egress and is logged, with the policy that now applies to the host.
    def tls_failed_client(self, data) -> None:
        context = data.context
        server = context.server
        self._pending.pop(server.id, None)   # logged here, not as an attempt
        addr = server.address or ("", 0)
        host = context.client.sni or addr[0] or ""
        peer = server.peername
        policy = "fail-closed" if self.fail_closed else "pass-through"
        self._emit({
            "ts": _iso_now(),
            "mode": "metadata",
            "dst_host": host,
            "dst_ip": peer[0] if peer else "",
            "dst_port": addr[1],
            "bytes_out": 0,
            "bytes_in": 0,
            "error": "client refused the MITM: %s" % (data.conn.error or "TLS handshake failed"),
            "policy": policy,
        })
        if policy == "pass-through" and host and addr[1]:
            pattern = passthrough_pattern(host, addr[1])
            if pattern not in self._passthrough:
                self._passthrough.add(pattern)
                ctx.options.update(ignore_hosts=self._ignore_hosts())
                ctx.log.info("trigon-audit: %s:%s refused the MITM; passing it through from now on"
                             % (host, addr[1]))


addons = [AuditLogger()]

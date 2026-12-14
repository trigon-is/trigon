#!/usr/bin/env python3
"""Summarize a Trigon `--audit` JSON Lines log into a human-readable report.

Usage:
    audit_summary.py [--air-gap] LOGFILE [OUTFILE]
    audit_summary.py --verify LOGFILE [HEAD]

Reads the JSONL audit log written by the audit gateway (schema v2, see
docs/audit-design.md §5) and emits a session summary: hash-chain status and
head, unique destinations by request count, total bytes, first/last
timestamps, decrypted-vs-metadata counts, DNS queries (counted apart from
connections, with every unique query name), and what the gateway refused (the
"blocked" record: REJECT counters for UDP, ICMP, IPv6, DNS that bypassed the
gateway, and other protocols). A log with neither connections nor DNS queries
yields an explicit zero-egress statement (FR-9). With --air-gap (the session ran
under `--air-gap --audit`) the statement covers a session that did talk to its
internal peers, e.g. the litellm sidecar: zero-egress is verified when every
connection went to an internal address and no DNS query was answered with a
public one (see _airgap_line). With OUTFILE, the summary goes to that file and a
one-line chain status goes to stdout (trigon-up.sh prints it); the exit status
is 1 if the chain does not verify.

--verify checks only the hash chain. Given HEAD (the head hash trigon-up.sh
printed at session end), it also fails if the log's head differs — the only way
to catch lines cut off the end, or a log rewritten wholesale with a recomputed
chain (§5.4).

Stdlib only — Trigon requires just a stock python3 on the host (mirrors
lib/parse_provider.py). The parser tolerates malformed/partial lines (an audit
log may be truncated if a session is killed) by skipping them rather than
failing, so a best-effort summary is always produced.

Importable: parse_log(), summarize(), and format_summary() are pure and are the
unit under test in tests/test_audit_summary.py.
"""
import hashlib
import ipaddress
import json
import sys
import unicodedata

SCHEMA_VERSION = 2
# `prev` of the first record. Must match compose/audit/audit_addon.py.
GENESIS = "0" * 64


def parse_log(text):
    """Parse JSONL text into a list of record dicts, skipping bad lines."""
    records = []
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            rec = json.loads(line)
        except (ValueError, TypeError):
            continue
        if not isinstance(rec, dict):
            continue
        records.append(rec)
    return records


def line_hash(line):
    """sha256 of one log line as written (without its newline)."""
    return hashlib.sha256(line.encode("utf-8")).hexdigest()


def verify_chain(text):
    """Check the v2 hash chain over the raw log text.

    Returns {"ok", "records", "head", "error", "line"}. "head" is the hash of
    the last line (GENESIS for an empty log); "line" is the 1-based line of the
    first failure. Unlike parse_log this is strict: a blank, malformed,
    unchained or unterminated line fails, since any of them can hide an edit.
    """
    result = {"ok": True, "records": 0, "head": GENESIS, "error": None, "line": None}

    def fail(lineno, error):
        result.update(ok=False, error=error, line=lineno)
        return result

    if not text:
        return result
    lines = text.split("\n")
    if lines[-1] != "":
        return fail(len(lines), "final line is not newline-terminated (truncated write?)")
    prev = GENESIS
    for lineno, line in enumerate(lines[:-1], 1):
        try:
            rec = json.loads(line)
        except ValueError:
            return fail(lineno, "not valid JSON")
        if not isinstance(rec, dict):
            return fail(lineno, "not a JSON object")
        if rec.get("v") != SCHEMA_VERSION or "prev" not in rec:
            return fail(lineno, "not a v%d chained record" % SCHEMA_VERSION)
        if rec["prev"] != prev:
            return fail(lineno, "prev does not match the hash of the line before it")
        prev = line_hash(line)
        result["records"] = lineno
    result["head"] = prev
    return result


def _chain_status(chain):
    if chain["ok"]:
        return "verified — %d records, head sha256:%s" % (chain["records"], chain["head"])
    return "BROKEN at line %d: %s" % (chain["line"], chain["error"])


def _to_int(value):
    try:
        return int(value)
    except (ValueError, TypeError):
        return 0


def is_internal(addr):
    """True/False for an internal (non-public) IP address; None if not an IP.

    Under --air-gap the gateway's only leg is an `internal: true` Docker network
    (private addresses), so a public address here means traffic got out.
    """
    try:
        return ipaddress.ip_address(str(addr)).is_private
    except ValueError:
        return None


def printable(text):
    """Text safe to print in a terminal: control/format characters escaped.

    Query names are chosen by the agent and can hold anything mitmproxy could
    decode, including escape sequences aimed at whoever reads the summary.
    """
    out = []
    for ch in str(text):
        if unicodedata.category(ch)[0] in "CZ" and ch != " ":
            out.append("\\x%02x" % ord(ch) if ord(ch) < 0x100 else "\\u%04x" % ord(ch))
        elif ch == "\\":
            out.append("\\\\")
        else:
            out.append(ch)
    return "".join(out)


def summarize(records):
    """Aggregate records into a summary dict.

    Connection records count as requests. `type: "dns"` records count as DNS
    queries, apart from connections, by query name (every question of a
    query). A `type: "blocked"` record holds the gateway's cumulative REJECT
    counters; the last one wins (an addon reload can write an earlier snapshot).
    """
    dests = {}            # host -> {"count", "bytes_out", "bytes_in", "ports"}
    total_out = total_in = 0
    decrypted = metadata = 0
    timestamps = []
    blocked = None
    connections = 0
    dns_queries = 0
    dns_names = {}        # qname -> {"count", "qtypes"}
    # For the --air-gap statement: where connections went, what DNS answered.
    not_internal = {}     # connections to a public or unrecorded address: host -> count
    failed = 0            # connect attempts that failed (no egress)
    dns_public = {}       # qname -> public answer IPs
    dns_forwarded = 0     # forwarded upstream; the outcome is not logged

    for rec in records:
        if rec.get("type") == "blocked":
            blocked = rec
            continue
        ts = rec.get("ts")
        if rec.get("type") == "dns":
            dns_queries += 1
            questions = rec.get("questions")
            if not isinstance(questions, list) or not questions:
                questions = [rec]
            for q in questions:
                if not isinstance(q, dict):
                    continue
                entry = dns_names.setdefault(str(q.get("qname") or "(none)"),
                                             {"count": 0, "qtypes": set()})
                entry["count"] += 1
                if q.get("qtype"):
                    entry["qtypes"].add(str(q["qtype"]))
            answers = rec.get("answers")
            public = [ip for ip in answers if is_internal(ip) is not True] \
                if isinstance(answers, list) else []
            if public:
                dns_public.setdefault(str(rec.get("qname") or "(none)"), []).extend(
                    str(ip) for ip in public)
            if rec.get("upstream") is not None:
                dns_forwarded += 1
            if isinstance(ts, str) and ts:
                timestamps.append(ts)
            continue
        connections += 1
        host = rec.get("dst_host") or rec.get("dst_ip") or "(unknown)"
        if rec.get("error"):
            failed += 1
        elif not (is_internal(rec.get("dst_ip")) or is_internal(rec.get("dst_host"))):
            # Public, or no address recorded: either way not shown to be internal.
            not_internal[host] = not_internal.get(host, 0) + 1
        port = rec.get("dst_port")
        entry = dests.setdefault(
            host, {"count": 0, "bytes_out": 0, "bytes_in": 0, "ports": set()}
        )
        entry["count"] += 1
        b_out = _to_int(rec.get("bytes_out"))
        b_in = _to_int(rec.get("bytes_in"))
        entry["bytes_out"] += b_out
        entry["bytes_in"] += b_in
        if port is not None:
            entry["ports"].add(port)
        total_out += b_out
        total_in += b_in
        if rec.get("mode") == "decrypted":
            decrypted += 1
        else:
            metadata += 1
        if isinstance(ts, str) and ts:
            timestamps.append(ts)

    timestamps.sort()
    return {
        "total_requests": connections,
        "unique_destinations": len(dests),
        "destinations": dests,
        "total_bytes_out": total_out,
        "total_bytes_in": total_in,
        "decrypted": decrypted,
        "metadata": metadata,
        "dns_queries": dns_queries,
        "dns_names": dns_names,
        "first_ts": timestamps[0] if timestamps else None,
        "last_ts": timestamps[-1] if timestamps else None,
        "blocked": _blocked_counts(blocked),
        "blocked_error": blocked.get("error") if blocked else None,
        "not_internal": not_internal,
        "failed_connects": failed,
        "dns_public": dns_public,
        "dns_forwarded": dns_forwarded,
    }


def _blocked_counts(rec):
    """{name: packets} from a blocked record, or None when there is none."""
    if rec is None:
        return None
    counts = {}
    raw = rec.get("blocked")
    if isinstance(raw, dict):
        for name, entry in raw.items():
            counts[str(name)] = _to_int(entry.get("packets") if isinstance(entry, dict) else entry)
    return counts


def _blocked_line(summary):
    counts = summary.get("blocked")
    if counts is None:
        return None
    parts = ["%s %d" % (name, counts[name]) for name in sorted(counts)]
    text = "Blocked (packets):   %s" % (", ".join(parts) or "none")
    if summary.get("blocked_error"):
        text += "  [counters incomplete: %s]" % summary["blocked_error"]
    return text


def _plural(n, word, plural=None):
    return "%d %s" % (n, word if n == 1 else (plural or word + "s"))


def _airgap_lines(summary):
    """The zero-egress statement for an `--air-gap --audit` session (FR-9).

    Verified when every connection that got through went to an internal
    address and no DNS answer was a public address. Failed connects are not
    egress. Forwarded (non-A/AAAA) queries carry no answer in the log; that they
    did not leave the host rests on Docker's resolver not forwarding on an
    internal network, which tests/smoke/audit-batch3.sh checks on the host.
    """
    conns = summary["total_requests"] - summary.get("failed_connects", 0)
    not_internal = summary.get("not_internal", {})
    dns_public = summary.get("dns_public", {})
    forwarded = summary.get("dns_forwarded", 0)
    failed = summary.get("failed_connects", 0)
    if not not_internal and not dns_public:
        text = ("Zero-egress (air-gapped): verified — %s, all to internal addresses; "
                "%s, none answered with a public address"
                % (_plural(conns, "connection"),
                   _plural(summary.get("dns_queries", 0), "DNS query", "DNS queries")))
        if forwarded:
            text += " (%d forwarded, outcome not logged)" % forwarded
        if failed:
            text += "; %s" % _plural(failed, "failed connect attempt")
        return [text + "."]
    out = ["Zero-egress (air-gapped): NOT verified — %s to a public or unrecorded address, "
           "%s answered with a public address:"
           % (_plural(sum(not_internal.values()), "connection"),
              _plural(len(dns_public), "DNS name"))]
    for host, count in sorted(not_internal.items()):
        out.append("  connection  %-40s %5d" % (printable(host), count))
    for name, ips in sorted(dns_public.items()):
        out.append("  dns         %-40s %s"
                   % (printable(name), ",".join(printable(ip) for ip in sorted(set(ips)))))
    return out


def format_summary(summary, chain=None, air_gap=False):
    """Render a summary dict (and optional verify_chain result) as a report.

    air_gap: the session ran under `--air-gap --audit`; adds the internal-only
    zero-egress statement (see _airgap_lines).
    """
    lines = ["Trigon audit — session summary", "=" * 34]
    if chain is not None:
        lines.append("Hash chain:          %s" % _chain_status(chain))

    blocked = _blocked_line(summary)
    dns_queries = summary.get("dns_queries", 0)
    if summary["total_requests"] == 0 and dns_queries == 0:
        lines.append("0 outbound requests, 0 DNS queries — zero-egress verified.")
        if blocked:
            lines.append(blocked)
        return "\n".join(lines) + "\n"

    if air_gap:
        lines.extend(_airgap_lines(summary))
    lines.append("Total requests:      %d" % summary["total_requests"])
    lines.append("DNS queries:         %d (%d unique names)"
                 % (dns_queries, len(summary.get("dns_names", {}))))
    lines.append("Unique destinations: %d" % summary["unique_destinations"])
    lines.append("Bytes out / in:      %d / %d"
                 % (summary["total_bytes_out"], summary["total_bytes_in"]))
    lines.append("Depth:               %d decrypted, %d metadata-only"
                 % (summary["decrypted"], summary["metadata"]))
    lines.append("First / last:        %s / %s"
                 % (summary["first_ts"] or "-", summary["last_ts"] or "-"))
    if blocked:
        lines.append(blocked)
    lines.append("")
    lines.append("Destinations (by request count):")

    ranked = sorted(
        summary["destinations"].items(),
        key=lambda kv: (-kv[1]["count"], kv[0]),
    )
    for host, d in ranked:
        ports = ",".join(str(p) for p in sorted(d["ports"])) or "-"
        lines.append(
            "  %-40s %5d req  %10d/%-10d B  ports %s"
            % (printable(host), d["count"], d["bytes_out"], d["bytes_in"], ports)
        )
    if not ranked:
        lines.append("  (none)")

    if summary.get("dns_names"):
        lines.append("")
        lines.append("DNS query names (by count; names can carry data, so all are listed):")
        for name, d in sorted(summary["dns_names"].items(),
                              key=lambda kv: (-kv[1]["count"], kv[0])):
            lines.append("  %-60s %5d  %s"
                         % (printable(name), d["count"], ",".join(sorted(d["qtypes"])) or "-"))
    return "\n".join(lines) + "\n"


def _read(log_path):
    try:
        # newline="" keeps the line endings exactly as written, for hashing.
        with open(log_path, encoding="utf-8", newline="") as fh:
            return fh.read()
    except FileNotFoundError:
        return ""  # No log written (e.g. gateway saw nothing) → zero-egress.


def main(argv):
    usage = ("Usage: audit_summary.py [--air-gap] LOGFILE [OUTFILE]\n"
             "       audit_summary.py --verify LOGFILE [HEAD]\n")
    air_gap = len(argv) > 1 and argv[1] == "--air-gap"
    if air_gap:
        argv = argv[:1] + argv[2:]
    if len(argv) < 2 or (argv[1] == "--verify" and len(argv) < 3):
        sys.stderr.write(usage)
        return 2

    if argv[1] == "--verify":
        chain = verify_chain(_read(argv[2]))
        if chain["ok"] and len(argv) > 3:
            expected = argv[3].lower()
            if expected.startswith("sha256:"):
                expected = expected[len("sha256:"):]
            if chain["head"] != expected:
                sys.stdout.write(
                    "MISMATCH — chain is intact but its head sha256:%s is not the "
                    "recorded head sha256:%s (lines removed from the end, or the log "
                    "was rewritten)\n" % (chain["head"], expected))
                return 1
        sys.stdout.write(_chain_status(chain) + "\n")
        return 0 if chain["ok"] else 1

    text = _read(argv[1])
    chain = verify_chain(text)
    report = format_summary(summarize(parse_log(text)), chain, air_gap=air_gap)

    if len(argv) > 2:
        with open(argv[2], "w", encoding="utf-8") as out:
            out.write(report)
        sys.stdout.write(_chain_status(chain) + "\n")
    else:
        sys.stdout.write(report)
    return 0 if chain["ok"] else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))

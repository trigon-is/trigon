#!/usr/bin/env python3
"""Unit + property-based tests for the --audit log serializer/parser.

Covers lib/audit_summary.py (host-side summary) and the pure redaction helper in
compose/audit/audit_addon.py. Property-based cases use the stdlib `random` module
only — Trigon requires just a stock python3, no pip packages (mirrors the rest of
tests/). PBT rules PBT-02/03/07/08/09 (round-trip, malformed-input robustness,
serializer/parser invariants) are the enforced targets, plus the schema-v2 hash
chain: any single-line edit, delete or reorder is detected.

Run: python3 -m unittest discover -s tests
"""
import contextlib
import hashlib
import io
import json
import os
import random
import re
import struct
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path
from types import SimpleNamespace as NS

REPO = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO / "lib"))
sys.path.insert(0, str(REPO / "compose" / "audit"))

import audit_summary  # noqa: E402
import audit_addon    # noqa: E402
import healthcheck    # noqa: E402


def make_record(rng, mode=None):
    """Generate a record body the way the gateway addon would (pre-chaining)."""
    host = rng.choice(["api.anthropic.com", "github.com", "example.org", ""])
    mode = mode or rng.choice(["metadata", "decrypted"])
    rec = {
        "v": 2,
        "ts": "2026-08-15T10:%02d:%02d.000Z" % (rng.randint(0, 59), rng.randint(0, 59)),
        "mode": mode,
        "dst_host": host,
        "dst_ip": "203.0.113.%d" % rng.randint(1, 254),
        "dst_port": rng.choice([80, 443, 4000]),
        "bytes_out": rng.randint(0, 10000),
        "bytes_in": rng.randint(0, 100000),
    }
    if mode == "decrypted":
        rec["method"] = rng.choice(["GET", "POST"])
        rec["path"] = rng.choice(["/v1/messages", "/repos/x/y"])
        rec["status"] = rng.choice([200, 404, 500])
    return rec


def serialize(records):
    return "".join(json.dumps(r, separators=(",", ":")) + "\n" for r in records)


def chained_lines(records):
    """Serialize records exactly as the addon writes them (v2, hash-chained)."""
    lines, prev = [], audit_addon.GENESIS
    for rec in records:
        line = audit_addon.chain_line(dict(rec), prev)
        lines.append(line)
        prev = audit_addon.line_hash(line)
    return lines


def text_of(lines):
    return "".join(line + "\n" for line in lines)


class TestSummaryUnit(unittest.TestCase):
    def test_empty_log_is_zero_egress(self):
        report = audit_summary.format_summary(audit_summary.summarize([]))
        self.assertIn("0 outbound requests", report)
        self.assertIn("zero-egress", report)

    def test_basic_aggregation(self):
        recs = [
            {"ts": "2026-08-15T10:00:00.000Z", "mode": "metadata",
             "dst_host": "api.anthropic.com", "dst_port": 443,
             "bytes_out": 100, "bytes_in": 200},
            {"ts": "2026-08-15T10:00:01.000Z", "mode": "decrypted",
             "dst_host": "api.anthropic.com", "dst_port": 443,
             "bytes_out": 50, "bytes_in": 75},
            {"ts": "2026-08-15T10:00:02.000Z", "mode": "metadata",
             "dst_host": "github.com", "dst_port": 443,
             "bytes_out": 10, "bytes_in": 20},
        ]
        s = audit_summary.summarize(recs)
        self.assertEqual(s["total_requests"], 3)
        self.assertEqual(s["unique_destinations"], 2)
        self.assertEqual(s["total_bytes_out"], 160)
        self.assertEqual(s["total_bytes_in"], 295)
        self.assertEqual(s["decrypted"], 1)
        self.assertEqual(s["metadata"], 2)
        self.assertEqual(s["first_ts"], "2026-08-15T10:00:00.000Z")
        self.assertEqual(s["last_ts"], "2026-08-15T10:00:02.000Z")

    def test_ranking_by_count_then_host(self):
        report = audit_summary.format_summary(audit_summary.summarize([
            {"mode": "metadata", "dst_host": "b.com", "dst_port": 443},
            {"mode": "metadata", "dst_host": "a.com", "dst_port": 443},
            {"mode": "metadata", "dst_host": "a.com", "dst_port": 443},
        ]))
        # a.com (2 reqs) must be listed before b.com (1 req).
        self.assertLess(report.index("a.com"), report.index("b.com"))


class TestParserRobustness(unittest.TestCase):
    def test_skips_malformed_lines(self):
        text = (
            '{"mode":"metadata","dst_host":"a.com","dst_port":443}\n'
            "not json at all\n"
            "\n"
            "   \n"
            '{"partial": \n'
            '[1,2,3]\n'            # valid json but not a dict
            '"a string"\n'         # valid json, not a dict
            '{"mode":"metadata","dst_host":"b.com","dst_port":80}\n'
        )
        recs = audit_summary.parse_log(text)
        self.assertEqual(len(recs), 2)

    def test_non_numeric_bytes_do_not_crash(self):
        recs = audit_summary.parse_log(
            '{"mode":"metadata","dst_host":"a.com","bytes_out":"oops","bytes_in":null}\n'
        )
        s = audit_summary.summarize(recs)
        self.assertEqual(s["total_bytes_out"], 0)
        self.assertEqual(s["total_bytes_in"], 0)


class TestPropertyBased(unittest.TestCase):
    """PBT-02/03/07/08/09 — round-trip and robustness invariants."""

    def test_roundtrip_preserves_counts_and_bytes(self):
        rng = random.Random(1234)
        for _ in range(200):
            n = rng.randint(0, 40)
            recs = [make_record(rng) for _ in range(n)]
            parsed = audit_summary.parse_log(serialize(recs))
            self.assertEqual(len(parsed), n)
            s = audit_summary.summarize(parsed)
            self.assertEqual(s["total_requests"], n)
            self.assertEqual(s["total_bytes_out"], sum(r["bytes_out"] for r in recs))
            self.assertEqual(s["total_bytes_in"], sum(r["bytes_in"] for r in recs))
            self.assertEqual(
                s["unique_destinations"],
                len({(r["dst_host"] or r["dst_ip"]) for r in recs}),
            )
            self.assertEqual(
                s["decrypted"], sum(1 for r in recs if r["mode"] == "decrypted"))

    def test_garbage_interleaving_never_raises_and_counts_valid(self):
        rng = random.Random(99)
        garbage = ["", "   ", "{", "}", "null", "12", "not json", "[]", '{"x"']
        for _ in range(200):
            recs = [make_record(rng) for _ in range(rng.randint(0, 20))]
            lines = [json.dumps(r) for r in recs]
            for _ in range(rng.randint(0, 10)):
                lines.insert(rng.randint(0, len(lines)), rng.choice(garbage))
            parsed = audit_summary.parse_log("\n".join(lines) + "\n")
            # Every generated record is a dict and must survive; garbage is dropped.
            self.assertEqual(len(parsed), len(recs))

    def test_summary_is_renderable_for_any_parsed_input(self):
        rng = random.Random(7)
        for _ in range(100):
            recs = [make_record(rng) for _ in range(rng.randint(0, 15))]
            report = audit_summary.format_summary(
                audit_summary.summarize(audit_summary.parse_log(serialize(recs))))
            self.assertIsInstance(report, str)
            self.assertTrue(report.endswith("\n"))


class TestHashChain(unittest.TestCase):
    """Schema v2: each line's `prev` is the sha256 of the line before it."""

    def test_addon_and_verifier_agree_on_constants(self):
        self.assertEqual(audit_addon.GENESIS, audit_summary.GENESIS)
        self.assertEqual(audit_addon.SCHEMA_VERSION, audit_summary.SCHEMA_VERSION)
        self.assertEqual(audit_summary.SCHEMA_VERSION, 2)

    def test_empty_log_verifies_with_genesis_head(self):
        chain = audit_summary.verify_chain("")
        self.assertTrue(chain["ok"])
        self.assertEqual(chain["records"], 0)
        self.assertEqual(chain["head"], audit_summary.GENESIS)

    def test_addon_output_verifies_and_head_is_last_line_hash(self):
        rng = random.Random(5)
        lines = chained_lines([make_record(rng) for _ in range(10)])
        chain = audit_summary.verify_chain(text_of(lines))
        self.assertTrue(chain["ok"], chain)
        self.assertEqual(chain["records"], 10)
        self.assertEqual(chain["head"], hashlib.sha256(lines[-1].encode()).hexdigest())
        self.assertEqual(json.loads(lines[0])["prev"], audit_summary.GENESIS)

    def test_chained_log_still_summarizes(self):
        rng = random.Random(6)
        recs = [make_record(rng) for _ in range(8)]
        s = audit_summary.summarize(audit_summary.parse_log(text_of(chained_lines(recs))))
        self.assertEqual(s["total_requests"], 8)
        self.assertEqual(s["total_bytes_out"], sum(r["bytes_out"] for r in recs))

    def test_summary_reports_chain_status_and_head(self):
        rng = random.Random(8)
        text = text_of(chained_lines([make_record(rng) for _ in range(3)]))
        chain = audit_summary.verify_chain(text)
        report = audit_summary.format_summary(
            audit_summary.summarize(audit_summary.parse_log(text)), chain)
        self.assertIn("verified — 3 records, head sha256:" + chain["head"], report)
        broken = audit_summary.verify_chain(text.replace('"prev":"', '"prev":"f', 1))
        report = audit_summary.format_summary(audit_summary.summarize([]), broken)
        self.assertIn("BROKEN at line 1", report)

    def test_v1_unterminated_and_blank_lines_fail(self):
        rng = random.Random(9)
        lines = chained_lines([make_record(rng) for _ in range(3)])
        v1 = '{"v":1,"mode":"metadata","dst_host":"a.com"}\n'
        self.assertFalse(audit_summary.verify_chain(v1)["ok"])
        self.assertFalse(audit_summary.verify_chain(text_of(lines)[:-1])["ok"])
        self.assertFalse(audit_summary.verify_chain(
            text_of(lines[:1]) + "\n" + text_of(lines[1:]))["ok"])

    def test_tail_hash_resumes_the_chain_across_an_addon_reload(self):
        rng = random.Random(10)
        lines = chained_lines([make_record(rng) for _ in range(4)])
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "session.jsonl")
            self.assertEqual(audit_addon.tail_hash(path), audit_addon.GENESIS)
            with open(path, "w") as fh:
                fh.write(text_of(lines[:2]))
            # A reloaded addon continues from the file's last line.
            prev = audit_addon.tail_hash(path)
            with open(path, "a") as fh:
                for rec in (make_record(rng), make_record(rng)):
                    line = audit_addon.chain_line(rec, prev)
                    fh.write(line + "\n")
                    prev = audit_addon.line_hash(line)
            with open(path) as fh:
                chain = audit_summary.verify_chain(fh.read())
            self.assertTrue(chain["ok"], chain)
            self.assertEqual(chain["records"], 4)

    def test_cli_verify_checks_the_recorded_head(self):
        rng = random.Random(11)
        lines = chained_lines([make_record(rng) for _ in range(5)])
        head = audit_addon.line_hash(lines[-1])
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "session.jsonl")
            with open(path, "w") as fh:
                fh.write(text_of(lines))
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                self.assertEqual(audit_summary.main(["x", "--verify", path]), 0)
                self.assertEqual(audit_summary.main(["x", "--verify", path, "sha256:" + head]), 0)
            # Cut the last line: the remaining chain is intact, only the head catches it.
            with open(path, "w") as fh:
                fh.write(text_of(lines[:-1]))
            with contextlib.redirect_stdout(out):
                self.assertEqual(audit_summary.main(["x", "--verify", path]), 0)
                self.assertEqual(audit_summary.main(["x", "--verify", path, head]), 1)
            self.assertIn("MISMATCH", out.getvalue())


def _edit_line(rng, line):
    """Return a different version of one log line (a single-line edit)."""
    rec = json.loads(line)
    choice = rng.randrange(4)
    if choice == 0:
        rec["bytes_out"] = rec["bytes_out"] + rng.randint(1, 1000)
    elif choice == 1:
        rec["dst_host"] = rng.choice(["evil.example", "x.test"]) + str(rng.random())
    elif choice == 2:
        rec["prev"] = hashlib.sha256(str(rng.random()).encode()).hexdigest()
    else:
        # Raw byte-level tamper: flip one character anywhere in the line.
        i = rng.randrange(len(line))
        return line[:i] + chr((ord(line[i]) + rng.randint(1, 25)) % 95 + 32) + line[i + 1:]
    return json.dumps(rec, separators=(",", ":"), sort_keys=True)


class TestHashChainProperties(unittest.TestCase):
    """PBT: any single-line edit, delete or reorder is detected.

    "Detected" means the chain fails to verify, or verifies to a head other than
    the one recorded at session end. A change that touches anything but the last
    line must also fail verification on its own, without the recorded head.
    """

    TRIALS = 300

    def _log(self, rng):
        n = rng.randint(1, 25)
        lines = chained_lines([make_record(rng) for _ in range(n)])
        return lines, audit_addon.line_hash(lines[-1])

    def _assert_detected(self, original, mutated, head, internal):
        self.assertNotEqual(original, mutated)
        chain = audit_summary.verify_chain(text_of(mutated))
        self.assertTrue(not chain["ok"] or chain["head"] != head,
                        "undetected mutation: %r" % (mutated,))
        if internal:
            self.assertFalse(chain["ok"], "chain alone missed a mid-log change")

    def test_any_single_line_edit_is_detected(self):
        rng = random.Random(2026)
        for _ in range(self.TRIALS):
            lines, head = self._log(rng)
            i = rng.randrange(len(lines))
            mutated = list(lines)
            mutated[i] = _edit_line(rng, lines[i])
            if mutated[i] == lines[i]:
                continue
            self._assert_detected(lines, mutated, head, internal=i < len(lines) - 1)

    def test_any_single_line_delete_is_detected(self):
        rng = random.Random(2027)
        for _ in range(self.TRIALS):
            lines, head = self._log(rng)
            i = rng.randrange(len(lines))
            mutated = lines[:i] + lines[i + 1:]
            self._assert_detected(lines, mutated, head, internal=i < len(lines) - 1)

    def test_any_reorder_is_detected(self):
        rng = random.Random(2028)
        for _ in range(self.TRIALS):
            lines, head = self._log(rng)
            if len(lines) < 2:
                continue
            i, j = sorted(rng.sample(range(len(lines)), 2))
            mutated = list(lines)
            mutated[i], mutated[j] = mutated[j], mutated[i]
            self._assert_detected(lines, mutated, head, internal=True)

    def test_unmodified_logs_always_verify(self):
        rng = random.Random(2029)
        for _ in range(self.TRIALS):
            lines, head = self._log(rng)
            chain = audit_summary.verify_chain(text_of(lines))
            self.assertTrue(chain["ok"])
            self.assertEqual(chain["head"], head)


class TestRedaction(unittest.TestCase):
    """NFR-1: query strings (which can carry tokens/keys) are stripped."""

    def test_strip_query_removes_everything_after_question_mark(self):
        self.assertEqual(audit_addon._strip_query("/v1/messages?api_key=SECRET"),
                         "/v1/messages")
        self.assertEqual(audit_addon._strip_query("/plain"), "/plain")
        self.assertEqual(audit_addon._strip_query(""), "")

    def test_iso_timestamp_shape(self):
        ts = audit_addon._iso_now()
        self.assertRegex(ts, r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$")


# `iptables -w -n -v -x -L TRIGON_EGRESS` as iptables-nft prints it, with the
# rules compose/audit/entrypoint.sh installs.
IPTABLES_LISTING = """\
Chain TRIGON_EGRESS (1 references)
    pkts      bytes target     prot opt in     out     source               destination
     310    18600 ACCEPT     0    --  *      lo      0.0.0.0/0            0.0.0.0/0
      52     3120 ACCEPT     0    --  *      *       0.0.0.0/0            0.0.0.0/0            owner UID match 0
       9      540 ACCEPT     6    --  *      *       0.0.0.0/0            0.0.0.0/0
       0        0 ACCEPT     17   --  *      *       0.0.0.0/0            0.0.0.0/0            udp dpt:53
      12      840 REJECT     17   --  *      *       0.0.0.0/0            0.0.0.0/0            /* trigon-blocked:udp */ reject-with icmp-port-unreachable
       3      252 REJECT     1    --  *      *       0.0.0.0/0            0.0.0.0/0            /* trigon-blocked:icmp */ reject-with icmp-admin-prohibited
       0        0 REJECT     0    --  *      *       0.0.0.0/0            0.0.0.0/0            /* trigon-blocked:other */ reject-with icmp-admin-prohibited
"""
IP6TABLES_LISTING = """\
Chain TRIGON_EGRESS (1 references)
    pkts      bytes target     prot opt in     out     source               destination
       0        0 ACCEPT     0    --  *      lo      ::/0                 ::/0
       2      160 REJECT     0    --  *      *       ::/0                 ::/0                 /* trigon-blocked:ipv6 */ reject-with icmp6-port-unreachable
"""


class FakeRun:
    """Stands in for subprocess.run: canned output per command name."""

    def __init__(self, outputs):
        self.outputs = outputs   # name -> (returncode, stdout, stderr) or an exception
        self.calls = []

    def __call__(self, cmd, **kwargs):
        self.calls.append(cmd)
        out = self.outputs[cmd[0]]
        if isinstance(out, Exception):
            raise out
        rc, stdout, stderr = out
        return audit_addon.subprocess.CompletedProcess(cmd, rc, stdout, stderr)


class TestBlockedRecord(unittest.TestCase):
    """Batch 2: the REJECT counters land in the log as a "blocked" record."""

    def test_parse_blocked_reads_only_tagged_rules(self):
        self.assertEqual(audit_addon.parse_blocked(IPTABLES_LISTING), {
            "udp": {"packets": 12, "bytes": 840},
            "icmp": {"packets": 3, "bytes": 252},
            "other": {"packets": 0, "bytes": 0},
        })
        self.assertEqual(audit_addon.parse_blocked(IP6TABLES_LISTING),
                         {"ipv6": {"packets": 2, "bytes": 160}})
        self.assertEqual(audit_addon.parse_blocked(""), {})

    def test_entrypoint_tags_match_what_the_parser_looks_for(self):
        # The comments are the only link between the rules and the counters.
        script = (REPO / "compose" / "audit" / "entrypoint.sh").read_text()
        tags = set(re.findall(r"--comment trigon-blocked:([a-z0-9]+)", script))
        self.assertEqual(tags, {"udp", "icmp", "other", "ipv6", "dns"})
        for cmd in audit_addon.BLOCKED_LISTINGS:
            self.assertIn("-L TRIGON_EGRESS", " ".join(cmd))
            self.assertIn("%s -N TRIGON_EGRESS" % cmd[0], script)

    def test_blocked_record_merges_both_families(self):
        run = FakeRun({"iptables": (0, IPTABLES_LISTING, ""),
                       "ip6tables": (0, IP6TABLES_LISTING, "")})
        rec = audit_addon.blocked_record(run)
        self.assertEqual(rec["type"], "blocked")
        self.assertEqual(sorted(rec["blocked"]), ["icmp", "ipv6", "other", "udp"])
        self.assertNotIn("error", rec)
        self.assertEqual(len(run.calls), 2)

    def test_unreadable_counters_are_an_error_not_zeros(self):
        run = FakeRun({"iptables": (4, "", "Permission denied (you must be root)"),
                       "ip6tables": FileNotFoundError("ip6tables")})
        rec = audit_addon.blocked_record(run)
        self.assertEqual(rec["blocked"], {})
        self.assertIn("iptables: exit 4 Permission denied", rec["error"])
        self.assertIn("ip6tables:", rec["error"])

    def test_done_writes_the_blocked_record_last_and_it_chains(self):
        logger = audit_addon.AuditLogger()
        logger._fh = io.StringIO()
        logger._fh.close = lambda: None      # keep the buffer readable
        logger._emit({"mode": "metadata", "dst_host": "github.com", "dst_port": 22,
                      "bytes_out": 1, "bytes_in": 2})
        run = FakeRun({"iptables": (0, IPTABLES_LISTING, ""),
                       "ip6tables": (0, IP6TABLES_LISTING, "")})
        real = audit_addon.blocked_record
        audit_addon.blocked_record = lambda: real(run)
        try:
            logger.done()
        finally:
            audit_addon.blocked_record = real
        text = logger._fh.getvalue()
        self.assertTrue(audit_summary.verify_chain(text)["ok"])
        last = json.loads(text.splitlines()[-1])
        self.assertEqual(last["type"], "blocked")
        self.assertEqual(last["blocked"]["udp"]["packets"], 12)

    def test_summary_counts_connections_and_reports_blocked(self):
        records = [
            {"mode": "metadata", "dst_host": "github.com", "dst_port": 22,
             "bytes_out": 10, "bytes_in": 20, "ts": "2026-11-17T10:00:00.000Z"},
            {"type": "blocked", "ts": "2026-11-17T10:00:01.000Z",
             "blocked": {"udp": {"packets": 1, "bytes": 60}}},
            {"type": "blocked", "ts": "2026-11-17T10:00:02.000Z",
             "blocked": {"udp": {"packets": 12, "bytes": 840},
                         "icmp": {"packets": 3, "bytes": 252}}},
        ]
        summary = audit_summary.summarize(records)
        self.assertEqual(summary["total_requests"], 1)
        self.assertEqual(summary["unique_destinations"], 1)
        self.assertEqual(summary["blocked"], {"udp": 12, "icmp": 3})   # last wins
        report = audit_summary.format_summary(summary)
        self.assertIn("Blocked (packets):   icmp 3, udp 12", report)
        self.assertIn("github.com", report)

    def test_zero_egress_still_shows_what_was_blocked(self):
        summary = audit_summary.summarize([{"type": "blocked", "blocked": {
            "udp": {"packets": 4, "bytes": 1}}, "error": "ip6tables: exit 1"}])
        report = audit_summary.format_summary(summary)
        self.assertIn("0 outbound requests", report)
        self.assertIn("udp 4", report)
        self.assertIn("counters incomplete: ip6tables: exit 1", report)

    def test_logs_without_a_blocked_record_say_nothing_about_it(self):
        report = audit_summary.format_summary(audit_summary.summarize([]))
        self.assertNotIn("Blocked", report)


# ── Batch 3: DNS ──────────────────────────────────────────────────────────────
def fake_dns_flow(questions, response=None, error=None, upstream=None,
                  transport="udp", op_code=0, packed=b"x" * 29):
    """A stand-in for mitmproxy's DNSFlow with just what dns_record reads."""
    qs = [NS(name=n, type=t) for n, t in questions]
    if isinstance(packed, Exception):
        # `packed` is a property on the real Message; a failing one needs a class.
        def boom(_self):
            raise packed
        req = type("Req", (), {"packed": property(boom)})()
        req.questions, req.op_code = qs, op_code
    else:
        req = NS(questions=qs, op_code=op_code, packed=packed)
    return NS(request=req, response=response,
              error=NS(msg=error) if error else None,
              client_conn=NS(transport_protocol=transport),
              server_conn=NS(address=upstream))


def rr(qtype, data):
    return NS(type=qtype, data=data)


class TestDnsRecord(unittest.TestCase):
    """Batch 3: one chained `type: "dns"` record per query."""

    def test_answered_query_has_rcode_and_answer_ips(self):
        resp = NS(response_code=0, answers=[
            rr(1, bytes([93, 184, 215, 14])),
            rr(5, b"\x03www\x00"),                         # CNAME: not an IP, skipped
            rr(28, bytes(15) + b"\x01")])
        rec = audit_addon.dns_record(fake_dns_flow([("example.com", 1)], response=resp))
        self.assertEqual(rec["type"], "dns")
        self.assertEqual((rec["qname"], rec["qtype"], rec["transport"]), ("example.com", "A", "udp"))
        self.assertEqual(rec["rcode"], "NOERROR")
        self.assertEqual(rec["answers"], ["93.184.215.14", "::1"])
        self.assertEqual(rec["bytes_out"], 29)
        self.assertNotIn("upstream", rec)
        self.assertNotIn("questions", rec)

    def test_nxdomain_and_unknown_codes_are_named(self):
        rec = audit_addon.dns_record(fake_dns_flow(
            [("x.invalid", 1)], response=NS(response_code=3, answers=[])))
        self.assertEqual((rec["rcode"], rec["answers"]), ("NXDOMAIN", []))
        rec = audit_addon.dns_record(fake_dns_flow(
            [("x", 99)], response=NS(response_code=9, answers=[])))
        self.assertEqual((rec["qtype"], rec["rcode"]), ("TYPE99", "RCODE9"))

    def test_forwarded_query_is_logged_before_any_answer(self):
        rec = audit_addon.dns_record(fake_dns_flow(
            [("secret.evil.example", 16)], upstream=("127.0.0.11", 53), transport="tcp"))
        self.assertEqual(rec["qtype"], "TXT")
        self.assertEqual(rec["upstream"], "127.0.0.11:53")
        self.assertEqual(rec["transport"], "tcp")
        self.assertNotIn("rcode", rec)

    def test_error_is_recorded(self):
        rec = audit_addon.dns_record(fake_dns_flow(
            [("a.example", 1)], error="Cannot resolve, dns_name_servers unknown."))
        self.assertIn("dns_name_servers unknown", rec["error"])

    def test_every_question_is_kept(self):
        rec = audit_addon.dns_record(fake_dns_flow(
            [("a.example", 1), ("data1.evil.example", 16)], upstream=("127.0.0.11", 53)))
        self.assertEqual(rec["qname"], "a.example")
        self.assertEqual(rec["questions"], [{"qname": "a.example", "qtype": "A"},
                                            {"qname": "data1.evil.example", "qtype": "TXT"}])
        rec = audit_addon.dns_record(fake_dns_flow([], upstream=("127.0.0.11", 53), op_code=5))
        self.assertEqual((rec["qname"], rec["qtype"], rec["opcode"]), ("", "", 5))

    def test_unpackable_query_still_gets_a_record(self):
        rec = audit_addon.dns_record(fake_dns_flow(
            [("a.example", 1)], upstream=("127.0.0.11", 53), packed=ValueError("bad")))
        self.assertEqual(rec["bytes_out"], 0)

    def test_healthcheck_match_is_exact(self):
        hc = audit_addon.HEALTHCHECK_QNAME
        self.assertTrue(audit_addon.is_healthcheck(fake_dns_flow([(hc, 16)]).request))
        for qs in ([(hc, 1)], [(hc.upper(), 16)], [(hc + ".x", 16)],
                   [(hc, 16), ("data.evil.example", 1)], []):
            self.assertFalse(audit_addon.is_healthcheck(fake_dns_flow(qs).request), qs)

    def _logger(self):
        logger = audit_addon.AuditLogger()
        logger._fh = io.StringIO()
        return logger

    def test_healthcheck_is_answered_locally_and_not_logged(self):
        built = []
        fake_dns = NS(ResourceRecord=lambda *a: built.append(a) or ("rr",) + a)
        real, audit_addon.dns = audit_addon.dns, fake_dns
        try:
            flow = fake_dns_flow([(audit_addon.HEALTHCHECK_QNAME, 16)],
                                 error="Cannot resolve, dns_name_servers unknown.")
            flow.request.succeed = lambda answers: NS(answers=answers)
            logger = self._logger()
            logger.dns_request(flow)
        finally:
            audit_addon.dns = real
        self.assertEqual(logger._fh.getvalue(), "")
        self.assertIsNone(flow.error)          # answered even with no name servers
        name, qtype, klass, ttl, data = built[0]
        self.assertEqual((name, qtype, klass), (audit_addon.HEALTHCHECK_QNAME, 16, 1))
        self.assertEqual(data, b"\x0f" + audit_addon.HEALTHCHECK_TXT.encode())

    def test_other_queries_are_logged_and_chained(self):
        logger = self._logger()
        logger.dns_request(fake_dns_flow([("c2VjcmV0.evil.example", 1)],
                                         response=NS(response_code=3, answers=[])))
        logger.dns_request(fake_dns_flow([("x.example", 16)], upstream=("127.0.0.11", 53)))
        text = logger._fh.getvalue()
        self.assertTrue(audit_summary.verify_chain(text)["ok"])
        recs = [json.loads(l) for l in text.splitlines()]
        self.assertEqual([r["qname"] for r in recs], ["c2VjcmV0.evil.example", "x.example"])

    def test_addon_and_healthcheck_agree_on_the_sentinel(self):
        self.assertEqual(audit_addon.HEALTHCHECK_QNAME, healthcheck.HEALTHCHECK_QNAME)
        self.assertEqual(audit_addon.HEALTHCHECK_TXT, healthcheck.HEALTHCHECK_TXT)
        self.assertEqual(audit_addon.TYPE_TXT, healthcheck.TYPE_TXT)


class TestHealthcheck(unittest.TestCase):
    """compose/audit/healthcheck.py: healthy only if the addon answered."""

    def reply(self, qid, rcode=0, ancount=1, marker=healthcheck.HEALTHCHECK_TXT):
        flags = 0x8180 | rcode
        q = healthcheck.dns_query(qid, healthcheck.HEALTHCHECK_QNAME, 16)[12:]
        answer = b"\xc0\x0c" + struct.pack("!HHIH", 16, 1, 0, len(marker) + 1) \
            + bytes([len(marker)]) + marker.encode()
        return struct.pack("!HHHHHH", qid, flags, 1, ancount, 0, 0) + q + answer

    def test_query_is_well_formed(self):
        q = healthcheck.dns_query(0x1234, "trigon-healthcheck.invalid", 16)
        qid, flags, qd, an, ns, ar = struct.unpack_from("!HHHHHH", q)
        self.assertEqual((qid, flags, qd, an, ns, ar), (0x1234, 0x0100, 1, 0, 0, 0))
        self.assertEqual(q[12:], b"\x12trigon-healthcheck\x07invalid\x00\x00\x10\x00\x01")

    def test_only_the_addons_answer_counts(self):
        self.assertTrue(healthcheck.answered_by_addon(self.reply(7), 7))
        self.assertFalse(healthcheck.answered_by_addon(self.reply(7), 8))           # wrong id
        self.assertFalse(healthcheck.answered_by_addon(self.reply(7, rcode=3, ancount=0), 7))
        self.assertFalse(healthcheck.answered_by_addon(self.reply(7, marker="other"), 7))
        self.assertFalse(healthcheck.answered_by_addon(b"\x00\x07", 7))             # short
        query = healthcheck.dns_query(7, healthcheck.HEALTHCHECK_QNAME, 16)
        self.assertFalse(healthcheck.answered_by_addon(query, 7))                   # an echo


class TestDnsSummary(unittest.TestCase):
    """audit_summary.py counts DNS apart from connections and lists every name."""

    def dns(self, qname, qtype="A", **extra):
        return dict({"type": "dns", "qname": qname, "qtype": qtype,
                     "ts": "2026-11-17T10:00:00.000Z"}, **extra)

    def test_dns_is_counted_apart_from_connections(self):
        records = [
            {"mode": "metadata", "dst_host": "github.com", "dst_port": 443,
             "bytes_out": 1, "bytes_in": 2, "ts": "2026-11-17T10:00:01.000Z"},
            self.dns("github.com"), self.dns("github.com", "AAAA"),
            self.dns("a.example", questions=[{"qname": "a.example", "qtype": "A"},
                                             {"qname": "b.example", "qtype": "TXT"}]),
        ]
        summary = audit_summary.summarize(records)
        self.assertEqual(summary["total_requests"], 1)
        self.assertEqual(summary["unique_destinations"], 1)
        self.assertEqual(summary["dns_queries"], 3)
        self.assertEqual(sorted(summary["dns_names"]), ["a.example", "b.example", "github.com"])
        self.assertEqual(summary["dns_names"]["github.com"]["qtypes"], {"A", "AAAA"})
        report = audit_summary.format_summary(summary)
        self.assertIn("DNS queries:         3 (3 unique names)", report)
        self.assertRegex(report, r"github\.com +2  A,AAAA")
        self.assertIn("b.example", report)

    def test_dns_only_session_is_not_zero_egress(self):
        report = audit_summary.format_summary(audit_summary.summarize(
            [self.dns("c2VjcmV0.evil.example")]))
        self.assertNotIn("zero-egress", report)
        self.assertIn("DNS queries:         1", report)
        self.assertIn("c2VjcmV0.evil.example", report)

    def test_empty_log_states_zero_dns_too(self):
        report = audit_summary.format_summary(audit_summary.summarize([]))
        self.assertIn("0 outbound requests, 0 DNS queries — zero-egress verified.", report)

    def test_names_are_escaped_for_the_terminal(self):
        report = audit_summary.format_summary(audit_summary.summarize(
            [self.dns("a\x1b[2Jb\\.example"), self.dns("bücher.example")]))
        self.assertNotIn("\x1b", report)
        self.assertIn("a\\x1b[2Jb\\\\.example", report)
        self.assertIn("bücher.example", report)

    def test_odd_dns_records_never_raise(self):
        rng = random.Random(3)
        junk = [None, 1, "", [], {}, [1, "x"], {"qname": None}, "x" * 300]
        for _ in range(300):
            rec = {"type": "dns"}
            for key in ("qname", "qtype", "questions", "ts", "answers", "upstream"):
                if rng.random() < 0.7:
                    rec[key] = rng.choice(junk)
            audit_summary.format_summary(audit_summary.summarize([rec]))
            audit_summary.format_summary(audit_summary.summarize([rec]), air_gap=True)


class TestAirGapSummary(unittest.TestCase):
    """`--air-gap --audit`: zero-egress means nothing left the internal network.

    A real air-gapped session talks to the litellm sidecar, so connections and
    resolved names are expected; they must all be internal addresses (FR-9).
    """

    def conn(self, ip, host=None, **extra):
        return dict({"mode": "metadata", "dst_host": host or ip, "dst_ip": ip,
                     "dst_port": 4000, "bytes_out": 10, "bytes_in": 20,
                     "ts": "2026-12-14T10:00:00.000Z"}, **extra)

    def dns(self, qname, **extra):
        return dict({"type": "dns", "qname": qname, "qtype": "A",
                     "ts": "2026-12-14T10:00:00.000Z"}, **extra)

    def report(self, records, air_gap=True):
        return audit_summary.format_summary(audit_summary.summarize(records), air_gap=air_gap)

    def test_internal_only_session_is_zero_egress(self):
        report = self.report([
            self.conn("172.18.0.3"), self.conn("172.18.0.3"),
            self.dns("litellm", rcode="NOERROR", answers=["172.18.0.3"]),
            self.dns("api.anthropic.com", rcode="SERVFAIL", answers=[]),
            self.dns("x.example", qtype="TXT", upstream="127.0.0.11:53"),
        ])
        self.assertIn("Zero-egress (air-gapped): verified — 2 connections, all to internal "
                      "addresses; 3 DNS queries, none answered with a public address "
                      "(1 forwarded, outcome not logged).", report)
        self.assertNotIn("NOT verified", report)
        self.assertIn("Total requests:      2", report)   # the details still follow

    def test_failed_connects_are_not_egress(self):
        report = self.report([self.conn("172.18.0.3"),
                              self.conn("1.1.1.1", error="connect failed: unreachable",
                                        bytes_out=0, bytes_in=0)])
        self.assertIn("verified — 1 connection, all to internal addresses; 0 DNS queries", report)
        self.assertIn("; 1 failed connect attempt.", report)

    def test_a_public_connection_is_not_zero_egress(self):
        report = self.report([self.conn("172.18.0.3"),
                              self.conn("104.18.32.47", host="api.anthropic.com")])
        self.assertIn("Zero-egress (air-gapped): NOT verified — 1 connection to a public "
                      "or unrecorded address, 0 DNS names answered with a public address:", report)
        self.assertRegex(report, r"connection +api\.anthropic\.com +1")
        self.assertNotIn("verified —", report.replace("NOT verified —", ""))

    def test_a_connection_without_an_address_is_not_shown_internal(self):
        report = self.report([self.conn("", host="example.com")])
        self.assertIn("NOT verified", report)
        self.assertRegex(report, r"connection +example\.com +1")

    def test_an_ip_literal_host_counts_when_dst_ip_is_missing(self):
        report = self.report([self.conn("", host="10.0.0.5")])
        self.assertIn("Zero-egress (air-gapped): verified", report)

    def test_a_public_dns_answer_is_not_zero_egress(self):
        report = self.report([self.dns("evil.example", rcode="NOERROR",
                                       answers=["93.184.216.34", "10.0.0.1"])])
        self.assertIn("NOT verified — 0 connections to a public or unrecorded address, "
                      "1 DNS name answered with a public address:", report)
        self.assertRegex(report, r"dns +evil\.example +93\.184\.216\.34\n")
        self.assertNotIn("10.0.0.1", report.split("NOT verified")[1].split("Total")[0])

    def test_empty_log_keeps_the_plain_statement(self):
        report = self.report([])
        self.assertIn("0 outbound requests, 0 DNS queries — zero-egress verified.", report)
        self.assertNotIn("air-gapped", report)

    def test_without_air_gap_there_is_no_air_gap_statement(self):
        report = self.report([self.conn("172.18.0.3")], air_gap=False)
        self.assertNotIn("zero-egress", report.lower())

    def test_cli_flag(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = os.path.join(tmp, "s.jsonl")
            with open(log, "w", encoding="utf-8") as fh:
                fh.write(text_of(chained_lines([self.conn("172.18.0.3")])))
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                status = audit_summary.main(["audit_summary.py", "--air-gap", log])
            self.assertEqual(status, 0)
            self.assertIn("Zero-egress (air-gapped): verified", out.getvalue())
            self.assertIn("Hash chain:          verified — 1 records", out.getvalue())


class TestDecryptPortScope(unittest.TestCase):
    """Decrypt mode intercepts :80/:443 only; mitmproxy matches host:port."""

    def test_only_non_http_ports_are_ignored(self):
        rex = re.compile(audit_addon.NOT_HTTP_PORTS)
        for hostport in ("github.com:22", "db:5432", "x:8443", "1.2.3.4:4430", "x:8080"):
            self.assertTrue(rex.search(hostport), hostport)
        for hostport in ("api.anthropic.com:443", "example.com:80", "1.2.3.4:443"):
            self.assertFalse(rex.search(hostport), hostport)


class FakeOptions:
    """Stands in for mitmproxy's ctx.options; records every update."""

    def __init__(self):
        self.updates = []

    def update(self, **kw):
        self.updates.append(kw)


class TestDecryptRefusal(unittest.TestCase):
    """D2: a client that refuses the MITM is logged; then the policy applies.

    Checked against a real mitmdump 11.1.3 too (Batch 4, see audit.md): without
    the hook the refused connection left no record at all.
    """

    def setUp(self):
        self.options = FakeOptions()
        self.real_ctx = audit_addon.ctx
        audit_addon.ctx = NS(options=self.options, log=NS(info=lambda msg: None))

    def tearDown(self):
        audit_addon.ctx = self.real_ctx

    def logger(self, fail_closed=False):
        env = {"AUDIT_DECRYPT": "1", "AUDIT_DECRYPT_FAIL_CLOSED": "1" if fail_closed else "0"}
        with unittest.mock.patch.dict(os.environ, env):
            logger = audit_addon.AuditLogger()
        logger._fh = io.StringIO()
        return logger

    @staticmethod
    def refused(sni="pinned.example", address=("pinned.example", 443), peer=("93.184.216.34", 443)):
        server = NS(id="s1", address=address, peername=peer)
        return NS(context=NS(server=server, client=NS(sni=sni)),
                  conn=NS(error="The client does not trust the proxy's certificate"))

    def records(self, logger):
        return [json.loads(line) for line in logger._fh.getvalue().splitlines()]

    def test_refusal_is_logged_and_the_host_passes_through_after(self):
        logger = self.logger()
        logger._pending["s1"] = object()
        logger.tls_failed_client(self.refused())
        (rec,) = self.records(logger)
        self.assertEqual((rec["dst_host"], rec["dst_ip"], rec["dst_port"]),
                         ("pinned.example", "93.184.216.34", 443))
        self.assertEqual(rec["policy"], "pass-through")
        self.assertIn("client refused the MITM: The client does not trust", rec["error"])
        self.assertNotIn("s1", logger._pending)          # not logged twice as an attempt
        hosts = self.options.updates[-1]["ignore_hosts"]
        self.assertEqual(hosts[0], audit_addon.NOT_HTTP_PORTS)
        rex = [re.compile(h, re.IGNORECASE) for h in hosts]
        for hostport in ("pinned.example:443", "PINNED.example:443"):
            self.assertTrue(any(r.search(hostport) for r in rex), hostport)
        for hostport in ("other.example:443", "xpinned.example:443", "pinned.example:80",
                         "pinned.example.evil:443"):
            self.assertFalse(any(r.search(hostport) for r in rex), hostport)

    def test_a_second_refusal_does_not_update_the_options_again(self):
        logger = self.logger()
        logger.tls_failed_client(self.refused())
        logger.tls_failed_client(self.refused())
        self.assertEqual(len(self.records(logger)), 2)
        self.assertEqual(len(self.options.updates), 1)

    def test_without_sni_the_address_is_used(self):
        logger = self.logger()
        logger.tls_failed_client(self.refused(sni=None, address=("10.1.2.3", 443), peer=None))
        (rec,) = self.records(logger)
        self.assertEqual((rec["dst_host"], rec["dst_ip"]), ("10.1.2.3", ""))
        self.assertIn(audit_addon.passthrough_pattern("10.1.2.3", 443),
                      self.options.updates[-1]["ignore_hosts"])

    def test_fail_closed_logs_but_never_passes_through(self):
        logger = self.logger(fail_closed=True)
        logger.tls_failed_client(self.refused())
        (rec,) = self.records(logger)
        self.assertEqual(rec["policy"], "fail-closed")
        self.assertEqual(self.options.updates, [])

    def test_records_chain(self):
        logger = self.logger()
        logger.tls_failed_client(self.refused())
        logger._emit({"mode": "metadata", "dst_host": "pinned.example", "dst_port": 443,
                      "bytes_out": 5, "bytes_in": 9})
        self.assertTrue(audit_summary.verify_chain(logger._fh.getvalue())["ok"])

    def test_running_sets_the_scope_for_each_mode(self):
        with unittest.mock.patch.dict(os.environ, {"AUDIT_DECRYPT": "0"}):
            self.assertEqual(audit_addon.AuditLogger()._ignore_hosts(), [".*"])
        self.assertEqual(self.logger()._ignore_hosts(), [audit_addon.NOT_HTTP_PORTS])


if __name__ == "__main__":
    unittest.main()

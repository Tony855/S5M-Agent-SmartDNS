import hashlib
import importlib.util
import sys
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).parent
sys.path.insert(0, str(HERE))
import evidence
import plan

spec = importlib.util.spec_from_file_location("s5m_verify_plan_evidence", HERE / "verify_plan_evidence.py")
consumer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(consumer)

NOW = datetime(2026, 12, 3, 10, 0, 0, tzinfo=timezone.utc)
CONFIG = "a" * 64
DOC_A = {"qtype": "A", "marker": "signed-a", "source_path": "dns.nameserver[0]",
         "port": 443, "protocol": "doh", "endpoint_role": "routed-upstream"}
DOC_AAAA = {"qtype": "AAAA", "marker": "signed-aaaa", "source_path": "dns.nameserver[0]",
            "port": 443, "protocol": "doh", "endpoint_role": "routed-upstream"}


def make_plan():
    digests = [("A", "1" * 64), ("AAAA", "2" * 64)]
    payload = "S5M-DNS-EVIDENCE-SET-v1\\n" + "".join(
        f"{qtype}:{digest}\\n" for qtype, digest in sorted(digests))
    return {
        "schema_version": 2,
        "generation": 7,
        "generated_at": "2026-12-03T09:59:00Z",
        "expires_at": "2026-12-03T10:00:01Z",
        "config_sha256": CONFIG,
        "controller": {
            "host": "bind.example.net", "port": 443, "transport": "https",
            "purpose": "control-plane", "source": "controller.url",
            "resolved_addresses": ["8.8.8.8"], "resolution_ttl_seconds": 7200,
        },
        "bootstrap": {"dot_ipv4": [], "dot_ipv6": []},
        "proxy_endpoints": [],
        "data_sources": [],
        "dns_upstreams": [{
            "host": "resolver.example.net", "port": 443,
            "endpoint_role": "routed-upstream", "protocol": "doh",
            "routing_intent": "proxy", "proxy_group": "DNS-PROXY",
            "source_path": "dns.nameserver[0]",
            "resolved_addresses": ["1.1.1.1", "2606:4700:4700::1111"],
            "resolution_ttl_seconds": 600,
            "evidence_sha256": hashlib.sha256(payload.encode("ascii")).hexdigest(),
        }],
    }


class VerifyPlanEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.plan = make_plan()
        self.trust = {"schema_version": 1, "keys": []}
        self.mapping = {"dns.nameserver[0]": ["resolver-a.json", "resolver-aaaa.json"]}
        self.verified = {
            "resolver-a.json": {
                "valid": True, "qtype": "A", "document_sha256": "1" * 64,
                "answers": [{"address": "1.1.1.1", "ttl_seconds": 600}],
                "expires_at": "2026-12-03T10:30:00Z",
            },
            "resolver-aaaa.json": {
                "valid": True, "qtype": "AAAA", "document_sha256": "2" * 64,
                "answers": [{"address": "2606:4700:4700::1111", "ttl_seconds": 900}],
                "expires_at": "2026-12-03T10:30:00Z",
            },
        }
        self.patches = [
            patch.object(consumer, "_load_documents", return_value=[DOC_A, DOC_AAAA]),
            patch.object(consumer.evidence, "verify_evidence", side_effect=self.verify_document),
        ]
        for item in self.patches:
            item.start()
            self.addCleanup(item.stop)

    def verify_document(self, document, *_args, **kwargs):
        for key in ("source_path", "port", "protocol", "endpoint_role"):
            expected_key = "expected_" + key
            if document.get(key) != kwargs.get(expected_key):
                raise evidence.EvidenceError("signed DNS evidence endpoint identity does not match")
        return self.verified[
            "resolver-a.json" if document["qtype"] == "A" else "resolver-aaaa.json"
        ]

    def verify(self):
        return consumer.verify_plan_evidence(
            self.plan, self.trust, self.mapping, Path("/unused"),
            expected_config_sha256=CONFIG, now=NOW)

    def test_accepts_matching_signed_evidence_commitment(self):
        result = self.verify()
        self.assertTrue(result["valid"])
        self.assertEqual(result["signed_evidence_documents"], 2)
        self.assertEqual(result["dns_endpoints"], 1)

    def test_rejects_missing_or_unused_source_path_mapping(self):
        self.mapping = {}
        with self.assertRaisesRegex(consumer.PlanEvidenceError, "keys must exactly match"):
            self.verify()
        self.mapping = {"dns.nameserver[0]": ["a.json"], "dns.nameserver[1]": ["unused.json"]}
        with self.assertRaisesRegex(consumer.PlanEvidenceError, "keys must exactly match"):
            self.verify()

    def test_rejects_evidence_address_set_mismatch(self):
        self.verified["resolver-aaaa.json"]["answers"][0]["address"] = "2606:4700:4700::1001"
        with self.assertRaisesRegex(consumer.PlanEvidenceError, "address set"):
            self.verify()

    def test_rejects_evidence_ttl_mismatch(self):
        self.verified["resolver-a.json"]["answers"][0]["ttl_seconds"] = 500
        with self.assertRaisesRegex(consumer.PlanEvidenceError, "TTL"):
            self.verify()

    def test_rejects_plan_expiry_after_signed_evidence_expiry(self):
        self.verified["resolver-a.json"]["expires_at"] = "2026-12-03T09:30:00Z"
        with self.assertRaisesRegex(consumer.PlanEvidenceError, "expiry exceeds"):
            self.verify()

    def test_rejects_signed_evidence_replay_across_source_paths(self):
        self.plan["dns_upstreams"][0]["source_path"] = "dns.fallback[0]"
        self.mapping = {"dns.fallback[0]": ["resolver-a.json", "resolver-aaaa.json"]}
        with self.assertRaisesRegex(consumer.PlanEvidenceError, "endpoint identity"):
            self.verify()

    def test_rejects_wrong_evidence_digest(self):
        self.plan["dns_upstreams"][0]["evidence_sha256"] = "f" * 64
        with self.assertRaisesRegex(consumer.PlanEvidenceError, "digest"):
            self.verify()

    def test_rejects_non_v2_plan(self):
        self.plan["schema_version"] = 1
        del self.plan["dns_upstreams"]
        with self.assertRaisesRegex(consumer.PlanEvidenceError, "schema_version 2"):
            self.verify()

    def test_accepts_literal_dns_endpoint_without_evidence_mapping(self):
        endpoint = self.plan["dns_upstreams"][0]
        endpoint.update({
            "host": "1.1.1.1", "port": 853, "endpoint_role": "bootstrap",
            "protocol": "dot", "routing_intent": "direct", "proxy_group": None,
            "resolved_addresses": ["1.1.1.1"], "resolution_ttl_seconds": 7200,
            "evidence_sha256": None,
        })
        self.mapping = {}
        result = self.verify()
        self.assertTrue(result["valid"])
        self.assertEqual(result["signed_evidence_documents"], 0)


if __name__ == "__main__":
    unittest.main()

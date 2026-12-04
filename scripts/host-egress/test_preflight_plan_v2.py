import importlib.util
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

HERE = Path(__file__).parent
sys.path.insert(0, str(HERE))
spec = importlib.util.spec_from_file_location("s5m_plan_v2_preflight", HERE / "preflight_plan_v2.py")
preflight = importlib.util.module_from_spec(spec)
spec.loader.exec_module(preflight)


class ReadOnlyPlanV2PreflightTests(unittest.TestCase):
    def setUp(self):
        self.endpoint = {
            "host": "resolver.example.com", "port": 443,
            "endpoint_role": "routed-upstream", "protocol": "doh",
            "routing_intent": "proxy", "proxy_group": "DNS-PROXY",
            "source_path": "dns.nameserver[0]",
            "resolved_addresses": ["1.1.1.1"], "resolution_ttl_seconds": 300,
            "evidence_sha256": "a" * 64,
        }
        self.plan = {"schema_version": 2, "dns_upstreams": [dict(self.endpoint)]}
        self.extractor = [{
            "host": "resolver.example.com", "port": 443,
            "endpoint_role": "routed-upstream", "protocol": "doh",
            "routing_intent": "proxy", "proxy_group": "DNS-PROXY",
            "source_path": "dns.nameserver[0]", "evidence": [],
        }]

    def test_accepts_exact_typed_extractor_parity(self):
        result = preflight.compare_extractor(self.plan, self.extractor)
        self.assertTrue(result["source_paths_match"])
        self.assertEqual(result["dns_endpoints"], 1)

    def test_rejects_missing_or_extra_source_path(self):
        changed = dict(self.endpoint, source_path="dns.fallback[0]")
        self.plan["dns_upstreams"] = [changed]
        with self.assertRaisesRegex(preflight.PreflightError, "source_path mismatch"):
            preflight.compare_extractor(self.plan, self.extractor)

    def test_rejects_endpoint_field_mismatch(self):
        self.extractor[0]["proxy_group"] = "OTHER"
        with self.assertRaisesRegex(preflight.PreflightError, "proxy_group"):
            preflight.compare_extractor(self.plan, self.extractor)

    def test_rejects_duplicate_source_paths(self):
        self.extractor.append(dict(self.extractor[0]))
        with self.assertRaisesRegex(preflight.PreflightError, "unique"):
            preflight.compare_extractor(self.plan, self.extractor)

    def test_rejects_unexpected_extractor_schema_or_embedded_evidence(self):
        self.extractor[0]["unexpected"] = True
        with self.assertRaisesRegex(preflight.PreflightError, "unexpected schema"):
            preflight.compare_extractor(self.plan, self.extractor)
        del self.extractor[0]["unexpected"]
        self.extractor[0]["evidence"] = ["caller.json"]
        with self.assertRaisesRegex(preflight.PreflightError, "must be empty"):
            preflight.compare_extractor(self.plan, self.extractor)

    def test_rejects_non_v2_plan(self):
        self.plan["schema_version"] = 1
        with self.assertRaisesRegex(preflight.PreflightError, "schema_version 2"):
            preflight.compare_extractor(self.plan, self.extractor)

    def test_evidence_verification_is_mandatory_before_success(self):
        with patch.object(preflight.verify_plan_evidence, "verify_plan_evidence",
                          side_effect=preflight.verify_plan_evidence.PlanEvidenceError("bad signature")):
            with self.assertRaisesRegex(preflight.verify_plan_evidence.PlanEvidenceError, "bad signature"):
                preflight.validate_preflight(
                    self.plan, {}, {}, Path("/unused"), self.extractor,
                    config_sha256="b" * 64)

    def test_result_never_authorizes_apply_or_claims_mutation(self):
        verified = {
            "valid": True, "generation": 7, "config_sha256": "b" * 64,
            "signed_evidence_documents": 1,
        }
        with patch.object(preflight.verify_plan_evidence, "verify_plan_evidence", return_value=verified):
            result = preflight.validate_preflight(
                self.plan, {}, {}, Path("/unused"), self.extractor,
                config_sha256="b" * 64)
        self.assertFalse(result["firewall_mutated"])
        self.assertFalse(result["apply_authorized"])
        self.assertEqual(result["mode"], "read-only")


if __name__ == "__main__":
    unittest.main()

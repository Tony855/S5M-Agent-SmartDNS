#!/usr/bin/env python3
"""Read-only Plan v2 preflight: signed Evidence verification and Go extractor parity.

This command never invokes nft, Docker mutation, systemd, or the controller's
apply/remove operations. A successful result is validation only, not permission
to mutate host policy or proof of the running Mihomo config provenance.
"""
from __future__ import annotations

import argparse
import json
import hashlib
import sys
from pathlib import Path

import evidence
import plan
import verify_plan_evidence


class PreflightError(ValueError):
    pass


EXTRACTOR_KEYS = {
    "host", "port", "endpoint_role", "protocol", "routing_intent",
    "proxy_group", "source_path", "evidence",
}
BOUND_FIELDS = (
    "host", "port", "endpoint_role", "protocol",
    "routing_intent", "proxy_group", "source_path",
)


def _strict_json(raw: bytes, label: str):
    try:
        return json.loads(raw, object_pairs_hook=plan._unique_object)
    except (UnicodeDecodeError, json.JSONDecodeError, plan.PlanError) as exc:
        raise PreflightError(f"{label} contains invalid strict JSON: {exc}") from exc


def compare_extractor(plan_value: dict, extractor_value) -> dict:
    """Require exact one-to-one parity between Go's typed output and Plan v2."""
    if not isinstance(plan_value, dict) or plan_value.get("schema_version") != 2:
        raise PreflightError("read-only preflight accepts only schema_version 2 plans")
    planned = plan_value.get("dns_upstreams")
    if not isinstance(planned, list) or not isinstance(extractor_value, list):
        raise PreflightError("Plan dns_upstreams and Go extractor output must both be arrays")
    if not 1 <= len(planned) <= 128 or not 1 <= len(extractor_value) <= 128:
        raise PreflightError("DNS endpoint arrays must contain 1 to 128 entries")
    by_path = {}
    for index, item in enumerate(extractor_value):
        if not isinstance(item, dict) or set(item) != EXTRACTOR_KEYS:
            raise PreflightError(f"Go extractor entry {index} has an unexpected schema")
        path = item["source_path"]
        if not isinstance(path, str) or not path or path in by_path:
            raise PreflightError("Go extractor source_path values must be non-empty and unique")
        if item["evidence"] != []:
            raise PreflightError("Go extractor evidence field must be empty; Evidence paths are separately trusted inputs")
        by_path[path] = item
    plan_by_path = {}
    for index, item in enumerate(planned):
        if not isinstance(item, dict):
            raise PreflightError(f"Plan DNS endpoint {index} must be an object")
        path = item.get("source_path")
        if not isinstance(path, str) or not path or path in plan_by_path:
            raise PreflightError("Plan DNS source_path values must be non-empty and unique")
        plan_by_path[path] = item
    if set(by_path) != set(plan_by_path):
        missing = sorted(set(by_path) - set(plan_by_path))
        extra = sorted(set(plan_by_path) - set(by_path))
        raise PreflightError(f"Go extractor/Plan source_path mismatch (missing={missing}, extra={extra})")
    for path, extracted in by_path.items():
        endpoint = plan_by_path[path]
        for field in BOUND_FIELDS:
            if endpoint.get(field) != extracted.get(field):
                raise PreflightError(f"Go extractor/Plan mismatch at {path}: {field}")
    return {"dns_endpoints": len(planned), "extractor_entries": len(by_path), "source_paths_match": True}


def validate_preflight(plan_value: dict, trust_store: dict, evidence_map: dict,
                       evidence_base: Path, extractor_value, *, config_sha256: str) -> dict:
    verified = verify_plan_evidence.verify_plan_evidence(
        plan_value, trust_store, evidence_map, evidence_base,
        expected_config_sha256=config_sha256,
    )
    parity = compare_extractor(plan_value, extractor_value)
    return {
        "valid": True,
        "mode": "read-only",
        "schema_version": 2,
        "generation": verified["generation"],
        "config_sha256": verified["config_sha256"],
        "signed_evidence_documents": verified["signed_evidence_documents"],
        **parity,
        "firewall_mutated": False,
        "apply_authorized": False,
    }


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("plan", type=Path)
    parser.add_argument("--config-file", type=Path, required=True,
                        help="exact active merged-config artifact")
    parser.add_argument("--trust-store", type=Path, required=True)
    parser.add_argument("--evidence-map", type=Path, required=True)
    parser.add_argument("--extractor-json", type=Path, required=True,
                        help="root-owned JSON output from the Go dns-plan-extractor")
    args = parser.parse_args(argv)
    try:
        config_raw = evidence._read_regular(
            args.config_file, 16 * 1024 * 1024, "active config artifact", require_root=True)
        config_sha256 = hashlib.sha256(config_raw).hexdigest()
        plan_raw = evidence._read_regular(args.plan, 256 * 1024, "egress plan", require_root=True)
        extractor_raw = evidence._read_regular(
            args.extractor_json, 256 * 1024, "Go DNS extractor output", require_root=True)
        plan_value = _strict_json(plan_raw, "egress plan")
        extractor_value = _strict_json(extractor_raw, "Go DNS extractor output")
        trust = verify_plan_evidence._load_json(args.trust_store, 64 * 1024, "DNS trust store")
        mapping = verify_plan_evidence._load_json(args.evidence_map, 64 * 1024, "DNS evidence map")
        result = validate_preflight(
            plan_value, trust, mapping, args.evidence_map.parent, extractor_value,
            config_sha256=config_sha256)
        print(json.dumps(result, sort_keys=True))
        return 0
    except (OSError, evidence.EvidenceError, plan.PlanError,
            verify_plan_evidence.PlanEvidenceError, PreflightError, ValueError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

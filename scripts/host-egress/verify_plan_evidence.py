#!/usr/bin/env python3
"""Independently re-verify signed DNS evidence referenced by a schema-v2 plan.

A plan evidence digest is only a commitment. This consumer reopens the signed
documents, verifies their signatures and config/generation bindings, then
recomputes the address set, TTL and evidence-set digest. It does not install
firewall rules or attest a live network path.
"""
from __future__ import annotations

import argparse
import hashlib
import ipaddress
import json
import sys
from datetime import datetime, timezone
from pathlib import Path

import evidence
import plan


class PlanEvidenceError(ValueError):
    pass


def _load_json(path: Path, limit: int, label: str) -> dict:
    try:
        value = evidence._strict_file(path, limit, label, require_root=True)
    except (OSError, evidence.EvidenceError) as exc:
        raise PlanEvidenceError(str(exc)) from exc
    if not isinstance(value, dict):
        raise PlanEvidenceError(f"{label} must be a JSON object")
    return value


def _is_literal(host: str) -> bool:
    try:
        ipaddress.ip_address(host)
        return True
    except ValueError:
        return False


def _load_documents(raw_paths, base: Path, label: str):
    if not isinstance(raw_paths, list) or not 1 <= len(raw_paths) <= 2:
        raise PlanEvidenceError(f"{label} requires one or two signed A/AAAA evidence paths")
    documents, seen = [], set()
    for raw_path in raw_paths:
        if not isinstance(raw_path, str) or not raw_path or Path(raw_path).is_absolute():
            raise PlanEvidenceError(f"{label} evidence paths must be non-empty relative paths")
        relative = Path(raw_path)
        if any(part in ("..", "") for part in relative.parts):
            raise PlanEvidenceError(f"{label} evidence path escapes the evidence-map directory")
        document = _load_json(base / relative, 128 * 1024, f"{label} DNS evidence")
        qtype = document.get("qtype")
        if qtype not in ("A", "AAAA") or qtype in seen:
            raise PlanEvidenceError(f"{label} must contain at most one A and one AAAA document")
        seen.add(qtype)
        documents.append(document)
    return documents


def verify_plan_evidence(plan_value: dict, trust_store: dict, evidence_map: dict,
                         evidence_base: Path, *, expected_config_sha256: str,
                         now: datetime | None = None) -> dict:
    validated = plan.validate_plan(plan_value, now=now,
                                   expected_config_sha256=expected_config_sha256)
    if validated["schema_version"] != 2:
        raise PlanEvidenceError("independent DNS evidence verification requires plan schema_version 2")
    if not isinstance(evidence_map, dict):
        raise PlanEvidenceError("DNS evidence map must be an object keyed by exact source_path")
    expected_sources = {
        item["source_path"] for item in validated["dns_upstreams"]
        if not _is_literal(item["host"])
    }
    if set(evidence_map) != expected_sources:
        raise PlanEvidenceError("DNS evidence map keys must exactly match hostname upstream source_path values")

    current = now or datetime.now(timezone.utc)
    plan_expiry = datetime.fromisoformat(validated["expires_at"].replace("Z", "+00:00"))
    verified_count = 0
    for index, endpoint in enumerate(validated["dns_upstreams"]):
        if _is_literal(endpoint["host"]):
            if endpoint["evidence_sha256"] is not None:
                raise PlanEvidenceError(f"dns_upstreams[{index}] literal endpoint must not carry evidence")
            continue
        source = endpoint["source_path"]
        documents = _load_documents(evidence_map[source], evidence_base, source)
        addresses, ttls, expiries, digests = [], [], [], []
        for document in documents:
            qtype = document.get("qtype")
            try:
                result = evidence.verify_evidence(
                    document, trust_store, expected_qname=endpoint["host"],
                    expected_qtype=qtype,
                    expected_config_sha256=validated["config_sha256"],
                    expected_generation=validated["generation"],
                    expected_source_path=endpoint["source_path"],
                    expected_port=endpoint["port"],
                    expected_protocol=endpoint["protocol"],
                    expected_endpoint_role=endpoint["endpoint_role"],
                    now=current)
            except evidence.EvidenceError as exc:
                raise PlanEvidenceError(f"{source} evidence verification failed: {exc}") from exc
            verified_count += 1
            for answer in result["answers"]:
                if answer["address"] not in addresses:
                    addresses.append(answer["address"])
                ttls.append(answer["ttl_seconds"])
            expiries.append(datetime.fromisoformat(result["expires_at"].replace("Z", "+00:00")))
            digests.append((result["qtype"], result["document_sha256"]))

        if not addresses:
            raise PlanEvidenceError(f"{source} has no verified DNS answers")
        # Keep this byte-level contract identical to generate_plan.py v1.
        digest_payload = "S5M-DNS-EVIDENCE-SET-v1\\n" + "".join(
            f"{qtype}:{digest}\\n" for qtype, digest in sorted(digests))
        digest = hashlib.sha256(digest_payload.encode("ascii")).hexdigest()
        if digest != endpoint["evidence_sha256"]:
            raise PlanEvidenceError(f"{source} signed evidence-set digest does not match the plan")
        if addresses != endpoint["resolved_addresses"]:
            raise PlanEvidenceError(f"{source} verified address set does not match the plan")
        if min(ttls) != endpoint["resolution_ttl_seconds"]:
            raise PlanEvidenceError(f"{source} verified DNS TTL does not match the plan")
        if plan_expiry > min(expiries):
            raise PlanEvidenceError(f"{source} plan expiry exceeds signed DNS evidence expiry")

    return {
        "valid": True,
        "schema_version": 2,
        "generation": validated["generation"],
        "config_sha256": validated["config_sha256"],
        "dns_endpoints": len(validated["dns_upstreams"]),
        "signed_evidence_documents": verified_count,
    }


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("plan", type=Path)
    parser.add_argument("--config-file", type=Path, required=True)
    parser.add_argument("--trust-store", type=Path, required=True)
    parser.add_argument("--evidence-map", type=Path, required=True,
                        help="root-owned JSON mapping source_path to relative signed evidence paths")
    args = parser.parse_args(argv)
    try:
        config_raw = evidence._read_regular(
            args.config_file, 16 * 1024 * 1024, "active config artifact", require_root=True)
        config_digest = hashlib.sha256(config_raw).hexdigest()
        plan_raw = evidence._read_regular(
            args.plan, 256 * 1024, "egress plan", require_root=True)
        try:
            plan_value = json.loads(plan_raw, object_pairs_hook=plan._unique_object)
        except (UnicodeDecodeError, json.JSONDecodeError, plan.PlanError) as exc:
            raise PlanEvidenceError(f"egress plan contains invalid strict JSON: {exc}") from exc
        trust = _load_json(args.trust_store, 64 * 1024, "DNS trust store")
        mapping = _load_json(args.evidence_map, 64 * 1024, "DNS evidence map")
        result = verify_plan_evidence(
            plan_value, trust, mapping, args.evidence_map.parent,
            expected_config_sha256=config_digest)
        print(json.dumps(result, sort_keys=True))
        return 0
    except (OSError, evidence.EvidenceError, plan.PlanError, PlanEvidenceError, ValueError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

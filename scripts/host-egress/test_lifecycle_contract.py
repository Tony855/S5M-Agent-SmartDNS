import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent


class LifecycleUnitContractTests(unittest.TestCase):
    def test_service_is_opt_in_oneshot_and_uses_owned_controller(self):
        service = (ROOT / "s5m-agent-egress.service").read_text()
        self.assertIn("Type=oneshot", service)
        self.assertIn("After=network-online.target docker.service", service)
        self.assertIn("ConditionPathExists=/etc/s5m-agent-egress/config.json", service)
        self.assertIn("/usr/local/libexec/s5m-agent-egress/controller.py apply", service)
        self.assertIn("CapabilityBoundingSet=CAP_NET_ADMIN", service)
        self.assertIn("ProtectSystem=strict", service)
        self.assertNotIn("ExecStartPre=-", service)

    def test_event_service_is_restarted_and_runs_host_monitor(self):
        service = (ROOT / "s5m-agent-egress-events.service").read_text()
        self.assertIn("Type=simple", service)
        self.assertIn("event_monitor.py monitor", service)
        self.assertIn("Restart=always", service)
        self.assertIn("After=network-online.target docker.service", service)
        self.assertIn("CapabilityBoundingSet=CAP_NET_ADMIN", service)
        self.assertIn("ProtectSystem=strict", service)

    def test_event_monitor_and_timer_share_controller_reconcile_path(self):
        monitor = (ROOT / "event_monitor.py").read_text()
        self.assertIn("controller.apply(config_path)", monitor)
        self.assertIn('"docker", "events"', monitor)
        self.assertIn('"type=container"', monitor)
        self.assertIn('"type=network"', monitor)
        self.assertNotIn('"container={name}"', monitor)
        self.assertIn("backoff = min(max_backoff, backoff * 2)", monitor)

    def test_timer_reconciles_after_boot_and_on_interval(self):
        timer = (ROOT / "s5m-agent-egress.timer").read_text()
        self.assertIn("OnBootSec=5s", timer)
        self.assertIn("OnUnitActiveSec=15s", timer)
        self.assertIn("Persistent=true", timer)
        self.assertIn("Unit=s5m-agent-egress.service", timer)

    def test_readme_capture_example_supplies_required_digest_image(self):
        readme = (ROOT / "README.md").read_text()
        self.assertIn("S5M_EGRESS_LAB_IMAGE=", readme)
        self.assertIn("@sha256:<replace-with-reviewed-64-hex-digest>", readme)

    def test_capture_lab_requires_immutable_image_reference(self):
        lab = (ROOT / "docker-dns-capture-lab.sh").read_text()
        self.assertIn("S5M_EGRESS_LAB_IMAGE:?Set S5M_EGRESS_LAB_IMAGE", lab)
        self.assertIn("@sha256:[a-f0-9]{64}", lab)
        self.assertIn('"$S5M_EGRESS_LAB_IMAGE" sleep infinity', lab)
        self.assertNotIn("nicolaka/netshoot:latest", lab)


    def test_capture_acceptance_is_fail_closed_and_emits_machine_report(self):
        verifier = (ROOT / "capture_acceptance.py").read_text()
        lab = (ROOT / "docker-dns-capture-lab.sh").read_text()
        self.assertIn('return 0 if report["status"] == "pass" else 1', verifier)
        self.assertIn('raise CaptureEvidenceError(f"missing or invalid counter: {key}")', verifier)
        self.assertIn("external_negative", verifier)
        self.assertIn("bridge_positive", verifier)
        self.assertIn('capture-acceptance.json', lab)
        self.assertIn('capture_acceptance.py', lab)
        self.assertIn('nsenter -t "$CONTAINER_PID" -n tcpdump', lab)
        self.assertIn('container-loopback.pcap', lab)
        self.assertIn('tcp443_control_frames', lab)
        self.assertIn('--tcp "$Q_TCP"', lab)
        self.assertIn('--v6tcp "$Q_V6_TCP"', lab)

    def test_installer_validates_before_install_and_never_deploys_agent(self):
        installer = (ROOT / "install-host-controller.sh").read_text()
        self.assertLess(installer.index('controller.py" check'), installer.index('install -d'))
        self.assertIn("systemctl enable --now s5m-agent-egress.timer", installer)
        self.assertIn("systemctl enable --now s5m-agent-egress-events.service", installer)
        self.assertIn("event_monitor.py", installer)
        self.assertIn("systemctl start s5m-agent-egress.service", installer)
        self.assertNotIn("docker compose", installer)
        self.assertNotIn("docker restart", installer)
        self.assertNotIn("nft flush", installer)


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""Host-side Docker lifecycle watcher; the systemd timer remains its fallback."""
from __future__ import annotations
import argparse, json, logging, os, subprocess, sys, time
from pathlib import Path
import controller

LOG = logging.getLogger("s5m-agent-egress-events")
CONTAINER_ACTIONS = {"create","start","restart","stop","die","destroy","rename","connect","disconnect","update"}

def event_requires_reconcile(event: dict, container_name: str) -> bool:
    if not isinstance(event, dict): return False
    kind, action = event.get("Type"), event.get("Action") or event.get("status")
    if not isinstance(action, str): return False
    action = action.lower()
    # Some Docker CLI/API versions omit Type from the JSON event formatter;
    # Actor.Attributes.name still identifies a filtered container event.
    if kind in (None, "container"):
        actor = event.get("Actor")
        if actor is None:
            actor = {}
        if not isinstance(actor, dict):
            return False
        attrs = actor.get("Attributes") or {}
        if not isinstance(attrs, dict):
            return False
        name = attrs.get("name", "")
        return isinstance(name, str) and name.lstrip("/") == container_name and action in CONTAINER_ACTIONS
    if kind == "network":
        return action in {"connect","disconnect","create","destroy","remove"}
    return False

def reconcile(config_path: Path) -> bool:
    try:
        controller.apply(config_path)
        LOG.info("egress rules reconciled")
        return True
    except Exception as exc:
        # A malformed Docker inspect response or an unexpected controller
        # exception must never kill the event loop. The periodic systemd timer
        # remains an independent retry path; failure is never reported ready.
        LOG.exception("egress reconciliation failed: %s", exc)
        return False

def monitor(config_path: Path, *, popen=subprocess.Popen, sleep=time.sleep, monotonic=time.monotonic, max_backoff=30, stable_stream_seconds=60, stop_after_disconnect=False) -> int:
    cfg = controller.load_config(config_path)
    name = cfg["container"]
    backoff = 2
    while True:
        proc = None
        try:
            proc = popen(["docker","events","--filter","type=container","--filter","type=network",
                          "--format","{{json .}}"],
                         stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)
            connected_at = monotonic()
            reconcile(config_path)
            if proc.stdout is None: raise OSError("Docker event stream has no stdout")
            for line in proc.stdout:
                try: event = json.loads(line)
                except (TypeError, ValueError):
                    LOG.error("malformed Docker event; forcing reconcile")
                    reconcile(config_path)
                    continue
                if event_requires_reconcile(event, name):
                    LOG.info("Docker %s/%s event", event.get("Type"), event.get("Action"))
                    reconcile(config_path)
            code = proc.wait()
            if stop_after_disconnect: return code or 0
            # Reset exponential backoff only after a genuinely stable stream.
            # Short-lived reconnect loops keep their accumulated delay.
            if monotonic() - connected_at >= stable_stream_seconds:
                backoff = 2
            LOG.warning("Docker event stream ended (%s); reconnecting", code)
        except (OSError, subprocess.SubprocessError) as exc:
            LOG.error("Docker event stream unavailable: %s", exc)
            if stop_after_disconnect: return 1
        finally:
            if proc is not None and proc.poll() is None:
                proc.terminate()
                try: proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill(); proc.wait()
        if stop_after_disconnect: return 1
        sleep(backoff)
        backoff = min(max_backoff, backoff * 2)

def main(argv=None):
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command",choices=("monitor",))
    parser.add_argument("--config",type=Path,default=Path("/etc/s5m-agent-egress/config.json"))
    args=parser.parse_args(argv)
    if os.geteuid()!=0:
        LOG.error("must run as root"); return 1
    logging.basicConfig(level=logging.INFO,format="%(asctime)s %(levelname)s %(message)s")
    try: return monitor(args.config)
    except (controller.GuardError,OSError,ValueError) as exc:
        LOG.error("event monitor failed: %s",exc); return 1

if __name__=="__main__": raise SystemExit(main())

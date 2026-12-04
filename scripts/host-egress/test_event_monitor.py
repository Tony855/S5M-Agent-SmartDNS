import importlib.util, io, json, subprocess, unittest
from pathlib import Path
from unittest.mock import patch
ROOT=Path(__file__).resolve().parent
spec=importlib.util.spec_from_file_location("s5m_agent_egress_events",ROOT/"event_monitor.py")
events=importlib.util.module_from_spec(spec); spec.loader.exec_module(events)

class EventFilterTests(unittest.TestCase):
    def test_container_lifecycle_actions(self):
        for action in ("create","start","restart","stop","die","destroy","rename"):
            self.assertTrue(events.event_requires_reconcile({"Type":"container","Action":action,
                "Actor":{"Attributes":{"name":"/s5m-agent"}}},"s5m-agent"))
    def test_ignores_other_container_and_event_types(self):
        self.assertFalse(events.event_requires_reconcile({"Type":"container","Action":"start",
            "Actor":{"Attributes":{"name":"other"}}},"s5m-agent"))
        self.assertFalse(events.event_requires_reconcile({"Type":"image","Action":"pull"},"s5m-agent"))
        self.assertFalse(events.event_requires_reconcile({},"s5m-agent"))

    def test_malformed_actor_shapes_are_rejected_by_event_filter(self):
        for actor in ("not-an-object", [], 7, {"Attributes": "not-an-object"},
                      {"Attributes": []}, {"Attributes": {"name": []}}):
            event={"Type":"container","Action":"start","Actor":actor}
            self.assertFalse(events.event_requires_reconcile(event,"s5m-agent"))
        self.assertFalse(events.event_requires_reconcile(
            {"Type":[],"Action":"start","Actor":{"Attributes":{"name":"s5m-agent"}}},
            "s5m-agent"))
    def test_network_topology_actions(self):
        for action in ("connect","disconnect","create","destroy","remove"):
            self.assertTrue(events.event_requires_reconcile({"Type":"network","Action":action},"s5m-agent"))
        self.assertFalse(events.event_requires_reconcile({"Type":"network","Action":"other"},"s5m-agent"))
    def test_reconcile_failure_is_not_reported_as_success(self):
        with patch.object(events.controller,"apply",side_effect=events.controller.GuardError("stopped")):
            self.assertFalse(events.reconcile(Path("/unused")))

    def test_unexpected_reconcile_exception_does_not_escape_event_loop(self):
        with patch.object(events.controller,"apply",side_effect=RuntimeError("unexpected inspect shape")):
            self.assertFalse(events.reconcile(Path("/unused")))

    def test_event_stream_subprocess_failure_is_handled(self):
        with patch.object(events.controller,"load_config",return_value={"container":"s5m-agent"}):
            def fail_popen(*args,**kwargs):
                raise subprocess.SubprocessError("docker events failed")
            self.assertEqual(events.monitor(Path("/unused"),popen=fail_popen,
                                            stop_after_disconnect=True),1)
    def test_monitor_subscribes_without_and_filter_and_discards_stderr(self):
        with patch.object(events.controller,"load_config",return_value={"container":"s5m-agent"}), \
             patch.object(events,"reconcile",return_value=True):
            class EmptyProcess:
                stdout=io.StringIO("")
                def wait(self): return 0
                def poll(self): return 0
            commands=[]
            popen_kwargs=[]
            def fake_popen(command, **kwargs):
                commands.append(command)
                popen_kwargs.append(kwargs)
                return EmptyProcess()
            events.monitor(Path("/unused"),popen=fake_popen,stop_after_disconnect=True)
            command=commands[0]
        self.assertIn("type=container",command)
        self.assertIn("type=network",command)
        self.assertNotIn("container=s5m-agent",command)
        self.assertIs(popen_kwargs[0]["stderr"],subprocess.DEVNULL)

    def test_malformed_json_line_forces_reconcile_and_monitor_continues(self):
        valid=json.dumps({"Type":"container","Action":"start",
                          "Actor":{"Attributes":{"name":"s5m-agent"}}})+"\n"
        class FakeProcess:
            stdout=io.StringIO("{not-json}\n"+valid)
            def wait(self): return 0
            def poll(self): return 0
        with patch.object(events.controller,"load_config",return_value={"container":"s5m-agent"}), \
             patch.object(events,"reconcile",return_value=True) as rec:
            self.assertEqual(events.monitor(Path("/unused"),popen=lambda *a,**k: FakeProcess(),
                                            stop_after_disconnect=True),0)
        # Startup reconciliation, malformed-line fail-safe reconciliation,
        # then the matching lifecycle event must all be observed.
        self.assertEqual(rec.call_count,3)

    def test_monitor_reconnects_after_event_stream_disconnect(self):
        class EmptyProcess:
            stdout=io.StringIO("")
            def wait(self): return 0
            def poll(self): return 0
        class StopAfterSecondDisconnect(Exception): pass
        starts=[]
        sleeps=[]
        def fake_popen(*args,**kwargs):
            starts.append(args[0])
            return EmptyProcess()
        def fake_sleep(delay):
            sleeps.append(delay)
            if len(sleeps)==2:
                raise StopAfterSecondDisconnect()
        with patch.object(events.controller,"load_config",return_value={"container":"s5m-agent"}), \
             patch.object(events,"reconcile",return_value=True) as rec:
            with self.assertRaises(StopAfterSecondDisconnect):
                events.monitor(Path("/unused"),popen=fake_popen,sleep=fake_sleep,\n                                    monotonic=lambda: next(elapsed))
        self.assertEqual(len(starts),2)
        self.assertEqual(sleeps,[2,4])
        # Each new stream gets an initial full reconciliation.
        self.assertEqual(rec.call_count,2)

    def test_monitor_resets_backoff_only_after_stable_stream(self):
        class EmptyProcess:
            stdout=io.StringIO("")
            def wait(self): return 0
            def poll(self): return 0
        starts=[]
        sleeps=[]
        # First stream is short, second is stable, third is short. The stable
        # stream resets the delay; short-lived streams do not.
        elapsed=iter((0, 1, 10, 71, 80, 81))
        def fake_popen(*args,**kwargs):
            starts.append(args[0])
            return EmptyProcess()
        def fake_sleep(delay):
            sleeps.append(delay)
            if len(sleeps)==3:
                raise RuntimeError("stop test loop")
        with patch.object(events.controller,"load_config",return_value={"container":"s5m-agent"}), \\
             patch.object(events,"reconcile",return_value=True):
            with patch.object(events.time,"monotonic",side_effect=lambda: next(elapsed)):
                with self.assertRaisesRegex(RuntimeError,"stop test loop"):
                    events.monitor(Path("/unused"),popen=fake_popen,sleep=fake_sleep)
        self.assertEqual(len(starts),3)
        self.assertEqual(sleeps,[2,2,4])

    def test_monitor_continues_after_reconcile_failure_and_recovers_on_next_event(self):
        events_text = "".join(json.dumps({"Type":"container","Action":action,
            "Actor":{"Attributes":{"name":"s5m-agent"}}})+"\n"
            for action in ("start","restart"))
        class FakeProcess:
            stdout=io.StringIO(events_text)
            def wait(self): return 0
            def poll(self): return 0
        outcomes=iter((False,False,True))
        with (patch.object(events.controller,"load_config",return_value={"container":"s5m-agent"}),
              patch.object(events,"reconcile",side_effect=lambda *_: next(outcomes)) as rec):
            self.assertEqual(events.monitor(Path("/unused"),popen=lambda *a,**k: FakeProcess(),
                                            stop_after_disconnect=True),0)
        # Startup reconcile fails; the first event also fails; the next event
        # still reaches reconcile and can recover without restarting the watcher.
        self.assertEqual(rec.call_count,3)

    def test_monitor_reconciles_on_start_and_matching_event(self):
        event=json.dumps({"Type":"container","Action":"start","Actor":{"Attributes":{"name":"s5m-agent"}}})+"\n"
        class FakeProcess:
            stdout=io.StringIO(event)
            def wait(self): return 0
            def poll(self): return 0
        with patch.object(events.controller,"load_config",return_value={"container":"s5m-agent"}), \
             patch.object(events,"reconcile",return_value=True) as rec:
            self.assertEqual(events.monitor(Path("/unused"),popen=lambda *a,**k: FakeProcess(),
                                            stop_after_disconnect=True),0)
        self.assertEqual(rec.call_count,2)

if __name__=="__main__": unittest.main()

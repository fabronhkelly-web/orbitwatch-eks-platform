"""python -m unittest discover scripts/tests"""

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import timeline  # noqa: E402

START = timeline.epoch("2026-12-20T14:00:00Z")
END = START + 7200


def prom(*series):
    return json.dumps({"data": {"result": [{"metric": m, "values": v} for m, v in series]}})


def samples(first, last):
    return [[START + t, "1"] for t in range(first, last, 15)]


class Timeline(unittest.TestCase):
    def build(self, files):
        with tempfile.TemporaryDirectory() as d:
            for name, text in files.items():
                (Path(d) / name).write_text(text, encoding="utf8")
            return timeline.build(Path(d), START, END, "test")

    def test_alert_pending_firing_resolved(self):
        label = {"alertname": "TleFailed", "severity": "warning"}
        out = self.build({
            "alerts.json": prom(({**label, "alertstate": "pending"}, samples(15, 600)),
                                ({**label, "alertstate": "firing"}, samples(615, 6000)),
                                ({"alertname": "Watchdog", "alertstate": "firing"}, samples(0, 15))),
            "for_state.json": prom((label, [[START + 15, str(START + 7)], [START + 30, str(START + 7)]]))})
        rows = [r.strip("| ").split(" | ") for r in out.splitlines() if r.startswith("| 12-20")]
        self.assertEqual([(r[0][6:], r[2]) for r in rows], [
            ("14:00:07", "TleFailed: condition true since this moment"),
            ("14:00:15", "TleFailed (warning) PENDING"),
            ("14:10:15", "TleFailed (warning) FIRING"),
            ("15:40:00", "TleFailed (warning) RESOLVED")])

    def test_still_firing_at_the_end(self):
        out = self.build({"alerts.json": prom(({"alertname": "A", "alertstate": "firing"}, samples(0, 7201)))})
        self.assertIn("already, when this timeline starts", out)
        self.assertIn("still firing when this timeline ends", out)
        self.assertNotIn("RESOLVED", out)

    def test_real_alertmanager_line(self):
        line = ('2026-12-20T14:10:38.090123456Z time=2026-12-20T14:10:38.090Z level=DEBUG source=retry_stage.go:189 '
                'msg="Notify success" component=dispatcher receiver=email integration=sns[0] '
                'aggrGroup="{}/{severity=\\"warning\\"}:{alertname=\\"X\\"}" attempts=1 '
                'alerts="OrbitWatchTleRefreshFailed: 1"\n')
        out = self.build({"alertmanager.log": line + line.replace("receiver=email", "receiver=nobody") + "garbage\n"})
        self.assertIn("| 12-20 14:10:38 | Alertmanager | notification delivered through sns[0]: "
                      "OrbitWatchTleRefreshFailed: 1 |", out)
        self.assertIn("Alertmanager: 1", out)

    def test_private_data_is_masked_and_nodes_keep_one_alias(self):
        out = self.build({"marks.txt": "\n".join([
            f"{START + 1} drain ip-10-42-1-2.ec2.internal for "
            "arn:aws:sts::111122223333:assumed-role/AWSReservedSSO_Admin_ab/jane.doe",
            f"{START + 2} gone: ip-10-42-1-2, next ip-10-42-9-9.ec2.internal from 203.0.113.7/32, "
            "mail jane@example.com, v1.15.5"])})
        for private in ("111122223333", "jane", "203.0.113.7", "10-42", "example.com"):
            self.assertNotIn(private, out)
        self.assertIn("drain node-1 for", out)
        self.assertIn("gone: node-1, next node-2 from <ip>/32, mail <email>, v1.15.5", out)

    def test_events_rollouts_and_karpenter(self):
        def event(kind, reason, message, at, **extra):
            return {"involvedObject": {"kind": kind, "name": "x", "namespace": "orbitwatch"}, "reason": reason,
                    "message": message, "metadata": {"creationTimestamp": at}, "firstTimestamp": at,
                    "lastTimestamp": at, "type": "Normal", **extra}
        out = self.build({
            "events.json": json.dumps({"items": [
                event("Rollout", "RolloutStepCompleted", "Step 1 completed", "2026-12-20T14:01:00Z"),
                event("Pod", "Pulled", "routine", "2026-12-20T14:01:00Z"),
                event("Pod", "Unhealthy", "probe | failed", "2026-12-20T14:02:00Z", type="Warning", count=3,
                      lastTimestamp="2026-12-20T14:03:00Z"),
                {**event("Pod", "Odd", "no object name", "2026-12-20T14:04:00Z", type="Warning"), "involvedObject": {}},
                event("Pod", "Killing", "too early", "2026-12-20T13:00:00Z")]}),
            "rollouts.log": '2026-12-20T14:01:01Z time="2026-12-20T14:01:01Z" level=info msg="Step 1 completed" '
                            'event_reason=RolloutStepCompleted\n',
            "karpenter.log": '2026-12-20T14:05:00Z {"level":"INFO","message":"initiating delete from interruption '
                             'message","messageKind":"spot_interrupted","NodeClaim":{"name":"apps-abc"}}\n'
                             '2026-12-20T14:05:01Z {"level":"DEBUG","message":"hidden"}\n'})
        self.assertEqual(out.count("Step 1 completed"), 1)
        self.assertIn("WARNING Unhealthy: orbitwatch/Pod/x: probe \\| failed (x3 until 14:03:00)", out)
        self.assertIn("WARNING Odd: ?/?: no object name", out)
        self.assertIn("NodeClaim=apps-abc, messageKind=spot_interrupted", out)
        for hidden in ("routine", "too early", "hidden"):
            self.assertNotIn(hidden, out)

    def test_missing_and_broken_sources_are_reported(self):
        failed = json.dumps({"msg": "refresh failed", "stage": "celestrak", "exception": "ReadTimeout"})
        out = self.build({
            "alerts.json": "<html>not json",
            "refresh.json": json.dumps({"data": {"result": [{"values": [[f"{int(START + 33)}000000000", failed]]}]}})})
        self.assertIn("Prometheus: **not readable**", out)
        self.assertIn("Karpenter: **not available**", out)
        self.assertIn("| 12-20 14:00:33 | Refresh job | refresh failed (stage=celestrak, exception=ReadTimeout) |", out)


if __name__ == "__main__":
    unittest.main()

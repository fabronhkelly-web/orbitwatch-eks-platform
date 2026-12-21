# Runbooks

One page per alert. The alert e-mail links straight to its page.

| Alert | Kind | Fires when |
|---|---|---|
| [OrbitWatchAvailabilityFastBurn](OrbitWatchAvailabilityFastBurn.md) | page | Availability budget burning over 14.4x too fast over 1 hour and 5 minutes |
| [OrbitWatchAvailabilityMediumBurn](OrbitWatchAvailabilityMediumBurn.md) | page | Availability budget burning over 6x too fast over 6 hours and 30 minutes |
| [OrbitWatchAvailabilitySlowBurn](OrbitWatchAvailabilitySlowBurn.md) | ticket | Availability budget burning over 1x too fast over 3 days and 6 hours |
| [OrbitWatchLatencyFastBurn](OrbitWatchLatencyFastBurn.md) | page | Latency budget burning over 14.4x too fast over 1 hour and 5 minutes |
| [OrbitWatchLatencyMediumBurn](OrbitWatchLatencyMediumBurn.md) | page | Latency budget burning over 6x too fast over 6 hours and 30 minutes |
| [OrbitWatchLatencySlowBurn](OrbitWatchLatencySlowBurn.md) | ticket | Latency budget burning over 1x too fast over 3 days and 6 hours |
| [OrbitWatchDown](OrbitWatchDown.md) | page | No API pod reachable for 2 minutes |
| [OrbitWatchCatalogStale](OrbitWatchCatalogStale.md) | ticket | Orbit data older than 6 hours, or sample data served |
| [OrbitWatchTleRefreshFailed](OrbitWatchTleRefreshFailed.md) | ticket | The last refresh job failed |
| [OrbitWatchPolicyDenied](OrbitWatchPolicyDenied.md) | ticket | Kyverno refused something in the app's namespace |
| [OrbitWatchModelIntegrity](OrbitWatchModelIntegrity.md) | page | The scorer refused the pinned model: signature, pin or digest wrong |
| [OrbitWatchModelLatencyFastBurn](OrbitWatchModelLatencyFastBurn.md) | page | Scoring latency budget burning over 14.4x too fast over 1 hour and 5 minutes |
| [OrbitWatchModelServerDown](OrbitWatchModelServerDown.md) | ticket | No scorer pod serving a verified model for 5 minutes |
| [OrbitWatchModelDrift](OrbitWatchModelDrift.md) | ticket | An input's PSI over 0.25 against the training sample, on 300+ objects |
| [OrbitWatchAnomalyRateSpike](OrbitWatchAnomalyRateSpike.md) | ticket | A model flags 5+ points more objects than expected, for 10 minutes |
| [OrbitWatchTrainingFailed](OrbitWatchTrainingFailed.md) | ticket | A training Job failed (not a gate refusal) |
| [VeleroBackupFailed](VeleroBackupFailed.md) | ticket | The last backup of a schedule (or the last ad-hoc one) failed or partly failed |
| [VeleroBackupMissing](VeleroBackupMissing.md) | page | No completed backup for 26 hours (RPO 24 h), or Velero reports nothing |

A **page** (severity critical) needs someone now and repeats every hour. A **ticket** (severity warning) waits for
working hours and is held back while the same SLO is paging. Everything is e-mailed through SNS, and again when resolved.

Without an alert of their own: [OrbitWatchSecurityEvent](OrbitWatchSecurityEvent.md), what to do when someone may have
got in, and the [audit queries](security-audit-queries.md) it uses.

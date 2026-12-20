# Audit queries

Who did what in the cluster, when, and from where. EKS writes every Kubernetes API request to the CloudWatch log group
`/aws/eks/orbitwatch/cluster`, where it is kept for 7 days. A record usually arrives within a few minutes.

**Run one:** CloudWatch → Logs Insights → choose the log group and the time range → paste. `scripts/p5.sh gd5` runs the
first two from this file. The results contain the account ID, names and IP addresses: mask them before sharing.

`who` is the IAM role and the name of the SSO session, for example `…:assumed-role/AWSReservedSSO_…/<person>`.

## Refused pods

```
fields @timestamp, user.username as who, sourceIPs.0 as ip, objectRef.name as pod, responseStatus.code as code, responseStatus.message as message
| filter @logStream like /^kube-apiserver-audit/
| filter objectRef.namespace = "orbitwatch" and objectRef.resource = "pods" and verb = "create"
| filter responseStatus.code >= 400 and responseStatus.message like /denied the request/
| sort @timestamp desc
| dedup auditID
| limit 50
```

## Shell access

The command is in `uri`. The verb is not filtered on purpose: newer `kubectl` versions open a shell with a GET, older
ones with a POST. The load generator's pod is left out because the lab's scripts query Prometheus from there; leave out
that line when investigating for real.

```
fields @timestamp, user.username as who, sourceIPs.0 as ip, objectRef.name as pod, objectRef.subresource as what, responseStatus.code as code, requestURI as uri
| filter @logStream like /^kube-apiserver-audit/
| filter objectRef.namespace = "orbitwatch" and objectRef.subresource in ["exec", "attach", "portforward", "ephemeralcontainers"]
| filter objectRef.name not like /^loadgen-/
| sort @timestamp desc
| dedup auditID
| limit 50
```

## Everything one person did

```
fields @timestamp, verb, objectRef.namespace as ns, objectRef.resource as resource, objectRef.subresource as sub, objectRef.name as name, responseStatus.code as code
| filter @logStream like /^kube-apiserver-audit/
| filter user.username like /<part of the session name>/ and verb not in ["list", "watch"]
| sort @timestamp desc
| dedup auditID
| limit 200
```

## Who read Secrets?

```
fields @timestamp, user.username as who, sourceIPs.0 as ip, verb, objectRef.namespace as ns, objectRef.name as secret
| filter @logStream like /^kube-apiserver-audit/
| filter objectRef.resource = "secrets" and verb in ["get", "list"] and user.username not like /^system:/
| sort @timestamp desc
| dedup auditID
| limit 100
```

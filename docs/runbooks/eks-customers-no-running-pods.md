# customers has no running pods

**Alarm:** `banking-obs-eks-customers-no-running-pods`  
**Emails from:** SNS topic `banking-obs-eks-alarms`  
**Fires when:** Container Insights `service_number_of_running_pods` for Service `customers` is below 1 for 2 minutes (missing data counts as breaching).  
**Impact:** Anything that calls `customers` fails. Checkout returns 503 and names `customers` as the failing dependency. `eks-checkout-availability` and the composite `eks-checkout-impact` usually fire too.

## 1. Confirm (first 2 minutes)

Pods, deployment, service and endpoints in one view:

```bash
kubectl -n banking get deploy,rs,pods,svc,endpoints -l app=customers -o wide
kubectl -n banking get endpoints customers
```

## 2. Find the cause

Recent events (scaling, scheduling, image pulls, OOM kills)

```bash
kubectl -n banking get events --sort-by=.lastTimestamp | tail -20
```

Why are the pods Pending?

```bash
kubectl -n banking describe pods -l app=customers | grep -A5 Events
```

What changed in the last revision?

```bash
kubectl -n banking rollout history deploy/customers
kubectl -n banking get deploy customers -o jsonpath='{.spec.strategy.type} {.spec.template.spec.nodeSelector}{"\n"}'
```

| Likely cause | How you recognise it |
|---|---|
| Scaled to 0 | `deploy` shows `0/0`; an event says *Scaled down replica set ... to 0* |
| Service selector doesn't match the pods | pods are `Running` but `endpoints` is `<none>` |
| Pods stuck `Pending` | `describe pod` says *didn't match Pod's node affinity/selector* or *Insufficient cpu/memory* |
| `ImagePullBackOff` | `describe pod` says *not found* for the image tag |
| `CrashLoopBackOff` / `OOMKilled` | `describe pod` → *Last State: Terminated, Reason: OOMKilled*, or the app logs a crash |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break eks-customers-no-running-pods</code>) does. Open it only after you have looked.</summary>

A deploy added `nodeSelector: workload=batch` (no node has that label) **and** switched the strategy to `Recreate`. Recreate killed all old pods first, and the new ones can't be scheduled: they stay `Pending` with *didn't match Pod's node affinity/selector*.

</details>

Roll back to the previous revision, then restore the safe rollout strategy:

```bash
kubectl -n banking rollout undo deploy/customers
kubectl -n banking patch deploy customers -p '{"spec":{"strategy":{"type":"RollingUpdate","rollingUpdate":{"maxUnavailable":0,"maxSurge":1}}}}'
kubectl -n banking rollout status deploy/customers
```

## 4. Verify

`kubectl -n banking get endpoints customers` lists 2 pod IPs, checkout returns 200 on http://localhost:8080, and the alarm returns to OK within about 2 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Keep `RollingUpdate` with `maxUnavailable: 0` (the template does): a bad change then never takes down the old pods. Validate scheduling constraints in staging first.

---
Practice: `scripts/chaos.sh break eks-customers-no-running-pods` · All runbooks: [README](README.md)

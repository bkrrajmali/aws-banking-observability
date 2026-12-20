# inventory has no running pods

**Alarm:** `banking-obs-eks-inventory-no-running-pods`  
**Emails from:** SNS topic `banking-obs-eks-alarms`  
**Fires when:** Container Insights `service_number_of_running_pods` for Service `inventory` is below 1 for 2 minutes (missing data counts as breaching).  
**Impact:** Anything that calls `inventory` fails. Checkout returns 503 and names `inventory` as the failing dependency. `eks-checkout-availability` and the composite `eks-checkout-impact` usually fire too.

## 1. Confirm (first 2 minutes)

Pods, deployment, service and endpoints in one view:

```bash
kubectl -n banking get deploy,rs,pods,svc,endpoints -l app=inventory -o wide
kubectl -n banking get endpoints inventory
```

## 2. Find the cause

Recent events (scaling, scheduling, image pulls, OOM kills)

```bash
kubectl -n banking get events --sort-by=.lastTimestamp | tail -20
```

Why do the pods keep restarting?

```bash
kubectl -n banking get pods -l app=inventory
kubectl -n banking describe pods -l app=inventory | grep -E -A3 'Last State|Limits'
```

| Likely cause | How you recognise it |
|---|---|
| Scaled to 0 | `deploy` shows `0/0`; an event says *Scaled down replica set ... to 0* |
| Service selector doesn't match the pods | pods are `Running` but `endpoints` is `<none>` |
| Pods stuck `Pending` | `describe pod` says *didn't match Pod's node affinity/selector* or *Insufficient cpu/memory* |
| `ImagePullBackOff` | `describe pod` says *not found* for the image tag |
| `CrashLoopBackOff` / `OOMKilled` | `describe pod` → *Last State: Terminated, Reason: OOMKilled*, or the app logs a crash |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break eks-inventory-no-running-pods</code>) does. Open it only after you have looked.</summary>

A deploy lowered the inventory memory limit to `24Mi` **and** used `Recreate`. Python can't even start in 24 MiB: every container is `OOMKilled` and the pods sit in `CrashLoopBackOff`. (Pod memory % on the EKS dashboard spikes to 100 % just before each kill.)

</details>

Roll back to the previous limits, then restore the safe rollout strategy:

```bash
kubectl -n banking rollout undo deploy/inventory
kubectl -n banking patch deploy inventory -p '{"spec":{"strategy":{"type":"RollingUpdate","rollingUpdate":{"maxUnavailable":0,"maxSurge":1}}}}'
kubectl -n banking rollout status deploy/inventory
```

## 4. Verify

`kubectl -n banking get endpoints inventory` lists 2 pod IPs, checkout returns 200 on http://localhost:8080, and the alarm returns to OK within about 2 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Size limits from observed usage (Container Insights `pod_memory_utilization_over_pod_limit`), and keep `RollingUpdate`/`maxUnavailable: 0`.

---
Practice: `scripts/chaos.sh break eks-inventory-no-running-pods` · All runbooks: [README](README.md)

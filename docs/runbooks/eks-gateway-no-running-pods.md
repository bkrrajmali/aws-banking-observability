# gateway has no running pods

**Alarm:** `banking-obs-eks-gateway-no-running-pods`  
**Emails from:** SNS topic `banking-obs-eks-alarms`  
**Fires when:** Container Insights `service_number_of_running_pods` for Service `gateway` is below 1 for 2 minutes (missing data counts as breaching).  
**Impact:** Anything that calls `gateway` fails. Customers can't open the app or check out. `eks-checkout-availability` and the composite `eks-checkout-impact` usually fire too.

## 1. Confirm (first 2 minutes)

Pods, deployment, service and endpoints in one view:

```bash
kubectl -n banking get deploy,rs,pods,svc,endpoints -l app=gateway -o wide
kubectl -n banking get endpoints gateway
```

## 2. Find the cause

Recent events (scaling, scheduling, image pulls, OOM kills)

```bash
kubectl -n banking get events --sort-by=.lastTimestamp | tail -20
```

Why is the desired count 0?

```bash
kubectl -n banking describe deploy gateway | grep -i -A2 replicas
```

| Likely cause | How you recognise it |
|---|---|
| Scaled to 0 | `deploy` shows `0/0`; an event says *Scaled down replica set ... to 0* |
| Service selector doesn't match the pods | pods are `Running` but `endpoints` is `<none>` |
| Pods stuck `Pending` | `describe pod` says *didn't match Pod's node affinity/selector* or *Insufficient cpu/memory* |
| `ImagePullBackOff` | `describe pod` says *not found* for the image tag |
| `CrashLoopBackOff` / `OOMKilled` | `describe pod` → *Last State: Terminated, Reason: OOMKilled*, or the app logs a crash |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break eks-gateway-no-running-pods</code>) does. Open it only after you have looked.</summary>

A *cost-saving script* scaled the gateway Deployment to 0 replicas. Nothing is crashing; there is simply nothing running. `kubectl get deploy gateway` shows `0/0`.

</details>

Scale it back:

```bash
kubectl -n banking scale deploy/gateway --replicas=2
kubectl -n banking rollout status deploy/gateway
```

## 4. Verify

`kubectl -n banking get endpoints gateway` lists 2 pod IPs, checkout returns 200 on http://localhost:8080, and the alarm returns to OK within about 2 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Manage replicas from Git (GitOps) or with an HPA whose `minReplicas` is at least 2, so a manual scale-down is reverted; add a PodDisruptionBudget.

---
Practice: `scripts/chaos.sh break eks-gateway-no-running-pods` · All runbooks: [README](README.md)

# catalog has no running pods

**Alarm:** `banking-obs-eks-catalog-no-running-pods`  
**Emails from:** SNS topic `banking-obs-eks-alarms`  
**Fires when:** Container Insights `service_number_of_running_pods` for Service `catalog` is below 1 for 2 minutes (missing data counts as breaching).  
**Impact:** Anything that calls `catalog` fails. Checkout returns 503 and names `catalog` as the failing dependency. `eks-checkout-availability` and the composite `eks-checkout-impact` usually fire too.

## 1. Confirm (first 2 minutes)

Pods, deployment, service and endpoints in one view:

```bash
kubectl -n banking get deploy,rs,pods,svc,endpoints -l app=catalog -o wide
kubectl -n banking get endpoints catalog
```

## 2. Find the cause

Recent events (scaling, scheduling, image pulls, OOM kills)

```bash
kubectl -n banking get events --sort-by=.lastTimestamp | tail -20
```

What is the pod waiting for?

```bash
kubectl -n banking get pods -l app=catalog
kubectl -n banking describe pods -l app=catalog | grep -i -m3 -A1 'image'
```

Which tags exist in ECR?

```bash
aws ecr list-images --repository-name bankapp --query 'imageIds[].imageTag' --output text
```

| Likely cause | How you recognise it |
|---|---|
| Scaled to 0 | `deploy` shows `0/0`; an event says *Scaled down replica set ... to 0* |
| Service selector doesn't match the pods | pods are `Running` but `endpoints` is `<none>` |
| Pods stuck `Pending` | `describe pod` says *didn't match Pod's node affinity/selector* or *Insufficient cpu/memory* |
| `ImagePullBackOff` | `describe pod` says *not found* for the image tag |
| `CrashLoopBackOff` / `OOMKilled` | `describe pod` → *Last State: Terminated, Reason: OOMKilled*, or the app logs a crash |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break eks-catalog-no-running-pods</code>) does. Open it only after you have looked.</summary>

A deploy pointed catalog at the image tag `v2.3.1-hotfix`, which was never pushed to ECR, **and** used the `Recreate` strategy. The old pods were killed and the new ones are stuck in `ImagePullBackOff`.

</details>

Roll back to the image that worked, then restore the safe rollout strategy:

```bash
kubectl -n banking rollout undo deploy/catalog
kubectl -n banking patch deploy catalog -p '{"spec":{"strategy":{"type":"RollingUpdate","rollingUpdate":{"maxUnavailable":0,"maxSurge":1}}}}'
kubectl -n banking rollout status deploy/catalog
```

## 4. Verify

`kubectl -n banking get endpoints catalog` lists 2 pod IPs, checkout returns 200 on http://localhost:8080, and the alarm returns to OK within about 2 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Deploy by immutable digest or a tag that CI has just pushed; keep `RollingUpdate`/`maxUnavailable: 0` so a bad image never replaces healthy pods.

---
Practice: `scripts/chaos.sh break eks-catalog-no-running-pods` · All runbooks: [README](README.md)

# orders has no running pods

**Alarm:** `banking-obs-eks-orders-no-running-pods`  
**Emails from:** SNS topic `banking-obs-eks-alarms`  
**Fires when:** Container Insights `service_number_of_running_pods` for Service `orders` is below 1 for 2 minutes (missing data counts as breaching).  
**Impact:** Anything that calls `orders` fails. Checkout returns 503 and names `orders` as the failing dependency. `eks-checkout-availability` and the composite `eks-checkout-impact` usually fire too.

## 1. Confirm (first 2 minutes)

Pods, deployment, service and endpoints in one view:

```bash
kubectl -n banking get deploy,rs,pods,svc,endpoints -l app=orders -o wide
kubectl -n banking get endpoints orders
```

## 2. Find the cause

Recent events (scaling, scheduling, image pulls, OOM kills)

```bash
kubectl -n banking get events --sort-by=.lastTimestamp | tail -20
```

Compare the Service selector with the pod labels:

```bash
kubectl -n banking get svc orders -o jsonpath='{.spec.selector}{"\n"}'
kubectl -n banking get pods -l app=orders --show-labels
```

| Likely cause | How you recognise it |
|---|---|
| Scaled to 0 | `deploy` shows `0/0`; an event says *Scaled down replica set ... to 0* |
| Service selector doesn't match the pods | pods are `Running` but `endpoints` is `<none>` |
| Pods stuck `Pending` | `describe pod` says *didn't match Pod's node affinity/selector* or *Insufficient cpu/memory* |
| `ImagePullBackOff` | `describe pod` says *not found* for the image tag |
| `CrashLoopBackOff` / `OOMKilled` | `describe pod` → *Last State: Terminated, Reason: OOMKilled*, or the app logs a crash |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break eks-orders-no-running-pods</code>) does. Open it only after you have looked.</summary>

Someone edited the `orders` **Service** and typed `app: order` instead of `app: orders`. The pods are fine and `Running`, but the Service selects nothing, so `endpoints` is empty and Container Insights counts 0 pods behind it.

</details>

Re-apply the known-good manifest (restores the selector)

```bash
kubectl apply -f build/k8s/20-orders.yaml
kubectl -n banking get endpoints orders
```

## 4. Verify

`kubectl -n banking get endpoints orders` lists 2 pod IPs, checkout returns 200 on http://localhost:8080, and the alarm returns to OK within about 2 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Never hand-edit live objects; change the manifest and apply it. A CI check (e.g. kubeconform plus a test that every Service has endpoints after deploy) catches selector typos.

---
Practice: `scripts/chaos.sh break eks-orders-no-running-pods` · All runbooks: [README](README.md)

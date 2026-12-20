# Composite: checkout is down AND a service has no pods

**Alarm:** `banking-obs-eks-checkout-impact` (composite)  
**Emails from:** SNS topic `banking-obs-eks-alarms`  
**Fires when:** `ALARM(eks-checkout-availability) AND (ALARM(any eks-<service>-no-running-pods))`.  
**Impact:** Customers can't check out, and the cause is already known: a service with no pods. This one email tells you both the symptom and where to look.

## 1. Confirm (first 2 minutes)

Which service has no pods?

```bash
scripts/chaos.sh status        # or the alarm list in the email
kubectl -n banking get deploy
```

## 2. Find the cause

Follow the runbook for that service:

docs/runbooks/eks-<service>-no-running-pods.md

| Likely cause | How you recognise it |
|---|---|
| Any of the no-pods causes | see the service's runbook |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break eks-checkout-impact</code>) does. Open it only after you have looked.</summary>

Inventory scaled to 0 replicas (the same as Drill 1).

</details>

Scale it back:

```bash
kubectl -n banking scale deploy/inventory --replicas=2
kubectl -n banking rollout status deploy/inventory
```

## 4. Verify

Both child alarms go to OK, then the composite does (you get OK emails for all three).

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Composite alarms cut noise: page on this one, and let the child alarms go to a lower-priority channel.

---
Practice: `scripts/chaos.sh break eks-checkout-impact` · All runbooks: [README](README.md)

# Cluster CPU is saturated

**Alarm:** `banking-obs-eks-node-cpu-high`  
**Emails from:** SNS topic `banking-obs-eks-alarms`  
**Fires when:** Container Insights `node_cpu_utilization` averages above 80 % for three 5-minute periods (so it takes about 15–20 minutes to fire).  
**Impact:** Pods are throttled: checkout gets slower, probes can time out and pods restart. New pods may not schedule.

## 1. Confirm (first 2 minutes)

Node and pod CPU:

```bash
kubectl top nodes
kubectl top pods -A --sort-by=cpu | head -10
```

## 2. Find the cause

Which workload is it, and does it have a CPU limit?

```bash
kubectl -n banking get deploy
kubectl -n banking get pods -l app=report-generator -o jsonpath='{.items[0].spec.containers[0].resources}'
```

| Likely cause | How you recognise it |
|---|---|
| A pod without CPU limits | `top pods` shows one workload using ~1000m+ per pod |
| Real traffic growth | all app pods busy; requests per minute up in Application Signals |
| Too few nodes | everything is busy and nothing stands out |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break eks-node-cpu-high</code>) does. Open it only after you have looked.</summary>

A `report-generator` Deployment (2 pods, one per node, no CPU limit) burns both CPUs on every node.

</details>

Stop the noisy workload:

```bash
kubectl -n banking delete deploy report-generator
```

If it has to run: give it a CPU limit (or move it to a separate node group)

```bash
kubectl -n banking set resources deploy/report-generator --limits=cpu=200m
```

## 4. Verify

`kubectl top nodes` drops back to normal straight away; the alarm needs three good 5-minute periods, so OK arrives about 10–15 minutes later.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Enforce default limits with a LimitRange in each namespace; run batch work on its own node group; consider Cluster Autoscaler or Karpenter.

---
Practice: `scripts/chaos.sh break eks-node-cpu-high` · All runbooks: [README](README.md)

# A worker node has failed

**Alarm:** `banking-obs-eks-failed-nodes`  
**Emails from:** SNS topic `banking-obs-eks-alarms`  
**Fires when:** Container Insights `cluster_failed_node_count` is above 0 for 3 minutes.  
**Impact:** Capacity is halved. After 5 minutes Kubernetes evicts the node's pods and reschedules them on the healthy node; if that node is full, pods stay Pending.

## 1. Confirm (first 2 minutes)

Node status:

```bash
kubectl get nodes -o wide
```

## 2. Find the cause

Why is it NotReady?

```bash
kubectl describe node <node-name> | grep -A8 Conditions
```

Look on the node itself (Session Manager)

```bash
NODE=<node-name> scripts/ec2-shell.sh --node "systemctl status kubelet --no-pager | head -15; journalctl -u kubelet -n 20 --no-pager"
```

| Likely cause | How you recognise it |
|---|---|
| kubelet stopped or crashed | conditions say *Kubelet stopped posting node status*; `systemctl status kubelet` is inactive |
| Disk or memory pressure | conditions `DiskPressure`/`MemoryPressure` are True |
| Instance impaired | EC2 status check failing for that instance |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break eks-failed-nodes</code>) does. Open it only after you have looked.</summary>

Someone stopped `kubelet` on the first worker node (`systemctl stop kubelet`). The instance is fine, but it stopped reporting to the control plane.

</details>

Start kubelet again:

```bash
NODE=<node-name> scripts/ec2-shell.sh --node "systemctl start kubelet; systemctl is-active kubelet"
```

Or replace the node (the managed node group launches a new one in a few minutes)

```bash
aws ec2 terminate-instances --instance-ids <instance-id-from-providerID>
```

## 4. Verify

`kubectl get nodes` shows both nodes `Ready`; evicted pods are Running again; the alarm returns to OK after 3 healthy minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Treat nodes as cattle: let the node group replace them. Node auto-repair in EKS managed node groups can do this automatically.

---
Practice: `scripts/chaos.sh break eks-failed-nodes` · All runbooks: [README](README.md)

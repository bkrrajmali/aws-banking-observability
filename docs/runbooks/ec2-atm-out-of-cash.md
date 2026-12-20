# An ATM is out of cash

**Alarm:** `banking-obs-ec2-atm-out-of-cash`  
**Emails from:** SNS topic `banking-obs-ec2-alarms`  
**Fires when:** `AtmsOutOfCash` is 1 or more for 2 minutes (an ATM holds less than ₹2,000).  
**Impact:** **Customers are turned away** at that ATM. CPU, memory, `/healthz` and `/stock` all look fine: only this business metric shows it.

## 1. Confirm (first 2 minutes)

Which ATM?

http://localhost:8081 → red Out of cash banner

or Logs Insights → banking-obs/ec2/atm-declines-by-atm

## 2. Find the cause

Why did nobody refill it?

Did ec2-atm-cash-low fire earlier? Was the cash van on Manual?

| Likely cause | How you recognise it |
|---|---|
| Missed the low-cash alert | `ec2-atm-cash-low` was in ALARM before this |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break ec2-atm-out-of-cash</code>) does. Open it only after you have looked.</summary>

ATM-AW-12 (Railway station) was emptied and the cash van is on Manual.

</details>

Refill it:

```bash
scripts/ec2-shell.sh "curl -s -X POST -H 'Content-Type: application/json' -d '{\"atm_id\":\"ATM-AW-12\"}' localhost:8080/api/atm/refill"
# or press Refill on ATM-AW-12 in the app
```

## 4. Verify

The ATM shows OK; the alarm returns to OK after 2 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Act on `ec2-atm-cash-low`; auto-dispatch the cash van for ATMs that empty.

---
Practice: `scripts/chaos.sh break ec2-atm-out-of-cash` · All runbooks: [README](README.md)

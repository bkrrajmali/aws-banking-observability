# ATMs are turning customers away

**Alarm:** `banking-obs-ec2-atm-declines-high`  
**Emails from:** SNS topic `banking-obs-ec2-alarms`  
**Fires when:** `AtmDeclines` above 5 a minute in 2 of the last 3 minutes.  
**Impact:** Many customers can't withdraw cash right now.

## 1. Confirm (first 2 minutes)

Which ATMs, and why?

Logs Insights → banking-obs/ec2/atm-declines-by-atm   (reason: cannot_dispense = no notes; insufficient_funds = customers' balances)

## 2. Find the cause

Traffic level and empty ATMs:

http://localhost:8081 → Out of cash count and the speed setting

| Likely cause | How you recognise it |
|---|---|
| ATMs empty | reason `cannot_dispense` |
| Account problems | reason `insufficient_funds` or `account_not_active` (customers, not the bank) |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break ec2-atm-declines-high</code>) does. Open it only after you have looked.</summary>

Four busy ATMs (AW-10, AW-11, AW-12, AW-17) were emptied during rush hour (480 a minute).

</details>

Refill every low or empty ATM:

```bash
scripts/ec2-shell.sh "curl -s -X POST -H 'Content-Type: application/json' -d '{\"all_low\":true}' localhost:8080/api/atm/refill"
```

Back to normal traffic:

```bash
scripts/ec2-shell.sh "curl -s -X POST -H 'Content-Type: application/json' -d '{\"per_minute\":60}' localhost:8080/api/atm/settings"
```

## 4. Verify

Declines drop to about 0 in the activity feed; the alarm returns to OK after 2–3 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Treat declines as a customer-facing SLI with its own SLO.

---
Practice: `scripts/chaos.sh break ec2-atm-declines-high` · All runbooks: [README](README.md)

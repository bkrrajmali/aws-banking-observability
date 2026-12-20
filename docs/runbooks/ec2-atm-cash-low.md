# An ATM is running low on cash

**Alarm:** `banking-obs-ec2-atm-cash-low`  
**Emails from:** SNS topic `banking-obs-ec2-alarms`  
**Fires when:** `MinCassetteFillPct` (the emptiest cassette across all ATMs) below 20 % for 2 minutes.  
**Impact:** Not an outage yet, but this ATM will start declining customers soon. Fix it before it becomes `ec2-atm-out-of-cash`.

## 1. Confirm (first 2 minutes)

Open the branch app:

http://localhost:8081   (scripts/05-open-apps.sh ec2) → ATM cash control room shows which ATM is Low

## 2. Find the cause

Why is it draining fast?

Logs Insights → banking-obs/ec2/atm-activity

check the speed setting: Rush hour drains busy ATMs in minutes

| Likely cause | How you recognise it |
|---|---|
| Busy period | Railway, Metro, Airport and Mall ATMs drain fastest |
| Missed replenishment | the cash van is on Manual |

## 3. Fix

<details><summary>What the practice fault (<code>scripts/chaos.sh break ec2-atm-cash-low</code>) does. Open it only after you have looked.</summary>

Rush hour (300 withdrawals a minute) with the cash van on Manual; ATM-AW-12 (Railway station) started at 22 %.

</details>

Refill it from the app (Refill button) or the API:

```bash
scripts/ec2-shell.sh "curl -s -X POST -H 'Content-Type: application/json' -d '{\"all_low\":true}' localhost:8080/api/atm/refill"
```

Back to normal traffic:

```bash
scripts/ec2-shell.sh "curl -s -X POST -H 'Content-Type: application/json' -d '{\"per_minute\":60}' localhost:8080/api/atm/settings"
```

## 4. Verify

The ATM shows OK in the app; the alarm returns to OK after 2 minutes.

```bash
scripts/chaos.sh check      # after a practice fault: confirms OK and scores you
```

## 5. Prevent it

Alert on *low*, not on *empty*, so there is time to act; schedule replenishment from the withdrawal trend; turn on the cash van for busy ATMs.

---
Practice: `scripts/chaos.sh break ec2-atm-cash-low` · All runbooks: [README](README.md)

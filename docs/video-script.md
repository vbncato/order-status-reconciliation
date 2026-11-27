# Video script (60–90 s)

Before recording, run `docker compose up -d --wait` and `scripts\demo.ps1` once, so that the
alerts and the n8n Executions list have data. Open three windows:

- a PowerShell terminal at the repository root,
- the n8n editor (logged in as operator@example.com),
- a browser tab with `http://localhost:8000/api/alerts`.

| Time | Screen | Action | Voice-over |
|---|---|---|---|
| 0:00–0:12 | Browser: `/api/alerts` | Show the newest alert | "This is what the operator sees: order ORD-…-02 needs attention. The store says *shipped*, the carrier says *delivered*. Here is the event that triggered the check, and the time." |
| 0:12–0:30 | n8n canvas | Pan left to right | "A store event enters through this webhook and is validated. PostgreSQL is asked whether we have seen this event_id before. If not, we call the carrier with a 3-second timeout, map both statuses to one model and compare them. Match and mismatch are saved in one transaction; a mismatch also creates the alert." |
| 0:30–0:40 | n8n canvas | Point at the lower branches | "Timeouts give 504, carrier errors 502. Only a failure log row is written, so the event can be re-delivered later." |
| 0:40–0:58 | Terminal | Run `.\scripts\demo.ps1` and scroll to steps 3–4 | "Sending the same event again returns DUPLICATE with the original alert, and the carrier is not even called. Two copies at the same time: both reached the carrier, but PostgreSQL's unique constraint keeps exactly one result and one alert." |
| 0:58–1:15 | Terminal | Scroll to step 7 | "Now the carrier hangs. The workflow gives up after 3 seconds with 504, and nothing is stored. The carrier recovers, the same event_id is sent again, and it's a normal MATCH." |
| 1:15–1:25 | Terminal | Final line `29 of 29 checks passed` | "Every scenario is checked against the real webhook and the database, and the run can be repeated without resetting anything." |

Optional cut-in: the n8n **Executions** tab, opening the 504 execution to show the HTTP node's
error output going into *Classify transport failure*.

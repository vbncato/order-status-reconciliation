# Sample store events

Synthetic payloads for manual requests. `scripts/demo.ps1` builds the same events with unique
IDs per run (`evt-<RunId>-NN`), so re-running the demo never collides with earlier data.
If you send these files by hand twice, the second request is a DUPLICATE by design.

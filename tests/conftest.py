import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Inside the test image the app lives in /srv/app; in a local checkout it lives in api/app.
for candidate in (ROOT / "api", ROOT):
    if (candidate / "app" / "carrier.py").exists():
        sys.path.insert(0, str(candidate))
        break

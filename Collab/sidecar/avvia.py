"""Avvia il sidecar senza dover entrare nella sua cartella (lo usa lo script in REAPER).

    python3 avvia.py host --da-reaper
    python3 avvia.py join <IP> --codice <C> --da-reaper
"""

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from jbg_collab.cli import main  # noqa: E402

raise SystemExit(main())

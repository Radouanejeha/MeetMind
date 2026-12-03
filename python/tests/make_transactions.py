"""TEST FIXTURE ONLY: generates a synthetic row-level transaction log with a known injected
problem (Android card payments failing with E1043 from 3 October). Never used by the app."""
import sys
import numpy as np
import pandas as pd

rng = np.random.default_rng(42)
days = pd.date_range("2026-08-01", "2026-10-31", freq="D")
rows = []
for d in days:
    for channel, ttype, n, base in [("Android", "Card payment", 900, 0.012), ("iOS", "Card payment", 800, 0.010),
                                    ("Android", "Transfer", 500, 0.008), ("iOS", "Transfer", 450, 0.008),
                                    ("Web", "Bill payment", 300, 0.015)]:
        rate = base
        if channel == "Android" and ttype == "Card payment" and d >= pd.Timestamp("2026-10-03"):
            rate = 0.048  # injected incident
        k = rng.binomial(n, rate)
        codes = np.where(rng.random(k) < (0.85 if rate > 0.04 else 0.3), "E1043", rng.choice(["E2210", "E0500", "E3301"], k))
        for i in range(n):
            failed = i < k
            rows.append((d + pd.Timedelta(minutes=int(rng.integers(0, 1440))), channel, ttype,
                         "FAILED" if failed else "SUCCESS", codes[i] if failed else "", round(float(rng.gamma(2, 40)), 2)))
df = pd.DataFrame(rows, columns=["timestamp", "channel", "transaction_type", "status", "error_code", "amount"])
df.sort_values("timestamp").to_csv(sys.argv[1], index=False)
print(len(df), "rows")

"""MeetMind analytics worker.

Deterministic calculations for the Business Intelligence engine. The LLM never computes numbers;
it asks this worker, which returns results together with provenance (source, hash, rows, method).

Protocol: one JSON request per line on stdin -> one JSON response per line on stdout.
  request : {"id": "...", "op": "profile", "params": {...}}
  response: {"id": "...", "ok": true, "result": {...}} | {"id": "...", "ok": false, "error": "..."}
The worker makes no network connections except to databases the user configured (read-only).
"""
from __future__ import annotations

import datetime as _dt
import hashlib
import json
import math
import os
import re
import sqlite3
import sys
import traceback
import warnings

import numpy as np
import pandas as pd
from scipy import stats

warnings.filterwarnings("ignore")

_CACHE: dict = {}
MAX_ROWS = 5_000_000


# --------------------------------------------------------------------------- helpers

def _jsonable(v):
    if isinstance(v, (np.integer,)):
        return int(v)
    if isinstance(v, (np.floating,)):
        f = float(v)
        return None if math.isnan(f) or math.isinf(f) else round(f, 10)
    if isinstance(v, float):
        return None if math.isnan(v) or math.isinf(v) else round(v, 10)
    if isinstance(v, (pd.Timestamp, _dt.datetime, _dt.date)):
        return v.isoformat()
    if isinstance(v, pd.Period):
        return str(v)
    if isinstance(v, (np.bool_,)):
        return bool(v)
    if isinstance(v, dict):
        return {str(k): _jsonable(x) for k, x in v.items()}
    if isinstance(v, (list, tuple)):
        return [_jsonable(x) for x in v]
    if v is pd.NaT:
        return None
    return v


def _records(df: pd.DataFrame, limit: int = 500):
    return [_jsonable(r) for r in df.head(limit).to_dict(orient="records")]


def _sha256(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


# --------------------------------------------------------------------------- read-only SQL

_FORBIDDEN = re.compile(
    r"\b(insert|update|delete|merge|upsert|drop|alter|create|truncate|grant|revoke|replace|attach|detach|"
    r"vacuum|reindex|copy|call|exec|execute|lock|comment|rename|set|use|begin|commit|rollback|pragma|into)\b",
    re.IGNORECASE,
)


def validate_select(sql: str) -> str:
    """Accepts a single read-only SELECT/WITH statement; rejects anything else."""
    stripped = re.sub(r"--[^\n]*|/\*.*?\*/", " ", sql, flags=re.S).strip().rstrip(";").strip()
    if not stripped:
        raise ValueError("Empty query")
    if ";" in stripped:
        raise ValueError("Only a single statement is allowed")
    if not re.match(r"^(select|with)\b", stripped, re.IGNORECASE):
        raise ValueError("Only SELECT queries are allowed (read-only access)")
    # Ignore string literals when scanning for forbidden keywords.
    no_strings = re.sub(r"'(?:''|[^'])*'", "''", stripped)
    m = _FORBIDDEN.search(no_strings)
    if m:
        raise ValueError(f"Keyword '{m.group(1).upper()}' is not allowed in read-only queries")
    return stripped


def _connect(conn: dict):
    kind = conn.get("type")
    timeout = int(conn.get("timeout_seconds", 30))
    if kind == "sqlite":
        path = conn["path"]
        c = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=timeout)
        return c
    if kind == "postgresql":
        import psycopg  # type: ignore
        c = psycopg.connect(host=conn["host"], port=conn.get("port", 5432), dbname=conn["database"], user=conn["user"],
                            password=conn.get("password"), connect_timeout=timeout,
                            options=f"-c default_transaction_read_only=on -c statement_timeout={timeout * 1000}")
        return c
    if kind == "mysql":
        import pymysql  # type: ignore
        c = pymysql.connect(host=conn["host"], port=int(conn.get("port", 3306)), database=conn["database"], user=conn["user"],
                            password=conn.get("password"), connect_timeout=timeout, read_timeout=timeout)
        with c.cursor() as cur:
            cur.execute("SET SESSION TRANSACTION READ ONLY")
        return c
    if kind == "sqlserver":
        import pyodbc  # type: ignore
        cs = (f"DRIVER={{{conn.get('driver', 'ODBC Driver 18 for SQL Server')}}};SERVER={conn['host']},{conn.get('port', 1433)};"
              f"DATABASE={conn['database']};UID={conn['user']};PWD={conn.get('password', '')};ApplicationIntent=ReadOnly;"
              f"Encrypt=yes;TrustServerCertificate={'yes' if conn.get('trust_server_certificate') else 'no'}")
        c = pyodbc.connect(cs, timeout=timeout)
        c.timeout = timeout
        return c
    if kind == "oracle":
        import oracledb  # type: ignore
        c = oracledb.connect(user=conn["user"], password=conn.get("password"), dsn=f"{conn['host']}:{conn.get('port', 1521)}/{conn['database']}")
        c.call_timeout = timeout * 1000
        with c.cursor() as cur:
            cur.execute("SET TRANSACTION READ ONLY")
        return c
    raise ValueError(f"Unsupported connector type: {kind}")


def op_sql_query(p):
    sql = validate_select(p["sql"])
    limit = int(p.get("limit", 10_000))
    conn = _connect(p["connection"])
    try:
        cur = conn.cursor()
        cur.execute(sql)
        cols = [d[0] for d in cur.description]
        rows = cur.fetchmany(limit + 1)
    finally:
        conn.close()
    truncated = len(rows) > limit
    df = pd.DataFrame([list(r) for r in rows[:limit]], columns=cols)
    key = "sql:" + hashlib.sha256((json.dumps(p["connection"].get("name", "")) + sql).encode()).hexdigest()[:16]
    _CACHE[key] = (df, {"source": p["connection"].get("name", p["connection"].get("type")), "query": sql,
                        "retrieved_at": _dt.datetime.now(_dt.timezone.utc).isoformat(), "rows": len(df), "truncated": truncated})
    return {"dataset_key": key, "columns": cols, "rows": _records(df, 200), "row_count": len(df), "truncated": truncated,
            "provenance": _CACHE[key][1]}


def op_sql_schema(p):
    conn = _connect(p["connection"])
    kind = p["connection"]["type"]
    try:
        cur = conn.cursor()
        if kind == "sqlite":
            cur.execute("SELECT name FROM sqlite_master WHERE type IN ('table','view') ORDER BY name")
            tables = [r[0] for r in cur.fetchall()]
            schema = {}
            for t in tables:
                cur.execute(f"PRAGMA table_info('{t}')")
                schema[t] = [{"name": r[1], "type": r[2]} for r in cur.fetchall()]
        else:
            cur.execute("SELECT table_name, column_name, data_type FROM information_schema.columns "
                        "WHERE table_schema NOT IN ('information_schema','pg_catalog','sys','mysql','performance_schema') "
                        "ORDER BY table_name, ordinal_position")
            schema = {}
            for t, c, d in cur.fetchall():
                schema.setdefault(t, []).append({"name": c, "type": d})
    finally:
        conn.close()
    return {"tables": schema}


def op_register_records(p):
    """Registers records fetched by the app (e.g. from a REST API) as a dataset for analysis."""
    df = _coerce(pd.DataFrame(p["records"]), p)
    key = "rec:" + hashlib.sha256(json.dumps(p["records"][:50], default=str).encode() + str(len(df)).encode()).hexdigest()[:16]
    _CACHE[key] = (df, {"source": p.get("source", "records"), "retrieved_at": p.get("retrieved_at"), "rows": len(df)})
    return {"dataset_key": key, "columns": list(df.columns), "row_count": len(df), "rows": _records(df, 50), "provenance": _CACHE[key][1]}


# --------------------------------------------------------------------------- datasets

def load_dataset(spec: dict):
    """Returns (DataFrame, provenance). spec: {path, sheet?} | {records} | {dataset_key}."""
    if "dataset_key" in spec:
        df, prov = _CACHE[spec["dataset_key"]]
        return _apply_filters(df, spec.get("filters")), prov
    if "records" in spec:
        df = pd.DataFrame(spec["records"])
        return _apply_filters(_coerce(df, spec), spec.get("filters")), {"source": spec.get("source", "inline data"), "rows": len(df)}
    path = spec["path"]
    stat = os.stat(path)
    key = f"{path}|{stat.st_mtime_ns}|{spec.get('sheet')}"
    if key not in _CACHE:
        ext = os.path.splitext(path)[1].lower()
        if ext in (".csv", ".txt"):
            df = pd.read_csv(path, sep=None, engine="python")
        elif ext in (".xlsx", ".xlsm", ".xls"):
            df = pd.read_excel(path, sheet_name=spec.get("sheet") or 0)
        elif ext == ".json":
            df = pd.read_json(path)
        elif ext == ".parquet":
            df = pd.read_parquet(path)
        else:
            raise ValueError(f"Unsupported data file: {ext}")
        if len(df) > MAX_ROWS:
            raise ValueError(f"Dataset has {len(df)} rows; the limit is {MAX_ROWS}")
        df = _coerce(df, spec)
        _CACHE[key] = (df, {"source": path, "sha256": _sha256(path), "rows": len(df),
                            "loaded_at": _dt.datetime.now(_dt.timezone.utc).isoformat()})
    df, prov = _CACHE[key]
    return _apply_filters(df, spec.get("filters")), prov


def _coerce(df: pd.DataFrame, spec: dict) -> pd.DataFrame:
    df = df.copy()
    df.columns = [str(c).strip() for c in df.columns]
    for c in spec.get("date_columns", []) or []:
        df[c] = pd.to_datetime(df[c], errors="coerce")
    for c in df.columns:
        if pd.api.types.is_object_dtype(df[c]) or pd.api.types.is_string_dtype(df[c]):
            sample = df[c].dropna().astype(str).head(50)
            if len(sample) and sample.str.match(r"^\d{4}-\d{2}-\d{2}").mean() > 0.9:
                df[c] = pd.to_datetime(df[c], errors="coerce")
    return df


def _apply_filters(df, filters):
    if not filters:
        return df
    for f in filters:
        col, op, val = f["column"], f.get("op", "=="), f.get("value")
        s = df[col]
        if op == "==":
            df = df[s == val]
        elif op == "!=":
            df = df[s != val]
        elif op == "in":
            df = df[s.isin(val)]
        elif op == ">=":
            df = df[s >= (pd.Timestamp(val) if pd.api.types.is_datetime64_any_dtype(s) else val)]
        elif op == "<":
            df = df[s < (pd.Timestamp(val) if pd.api.types.is_datetime64_any_dtype(s) else val)]
        else:
            raise ValueError(f"Unsupported filter op {op}")
    return df


# --------------------------------------------------------------------------- metrics

def _metric_parts(df: pd.DataFrame, metric: dict):
    """Returns (numerator, denominator) series-aggregations for a metric over df (scalar)."""
    t = metric["type"]
    if t == "ratio":
        return float(df[metric["numerator"]].sum()), float(df[metric["denominator"]].sum())
    if t == "failure_rate":
        failed = df[metric["status_column"]].astype(str).str.upper().isin([v.upper() for v in metric["failure_values"]])
        return float(failed.sum()), float(len(df))
    if t == "sum":
        return float(df[metric["column"]].sum()), 1.0
    if t == "mean":
        return float(df[metric["column"]].sum()), float(df[metric["column"]].count())
    if t == "count":
        return float(len(df)), 1.0
    raise ValueError(f"Unknown metric type {t}")


def _is_proportion(metric):
    return metric["type"] in ("ratio", "failure_rate")


def _metric_value(num, den):
    return num / den if den else None


def _grouped(df, metric, by):
    rows = []
    for key, g in df.groupby(by, dropna=False, observed=True):
        key = key if isinstance(key, tuple) else (key,)
        num, den = _metric_parts(g, metric)
        row = {c: _jsonable(k) for c, k in zip(by, key)}
        row.update({"value": _metric_value(num, den), "numerator": num, "denominator": den})
        rows.append(row)
    return rows


def _period_col(df, date_column, freq):
    return df[date_column].dt.to_period(freq).astype(str)


def op_profile(p):
    df, prov = load_dataset(p["dataset"])
    cols = []
    for c in df.columns:
        s = df[c]
        info = {"name": c, "dtype": str(s.dtype), "missing": int(s.isna().sum()), "unique": int(s.nunique())}
        if pd.api.types.is_numeric_dtype(s):
            d = s.describe(percentiles=[.25, .5, .75, .95])
            info.update({k: _jsonable(d.get(k)) for k in ["mean", "std", "min", "25%", "50%", "75%", "95%", "max"]})
        elif pd.api.types.is_datetime64_any_dtype(s):
            info.update({"min": _jsonable(s.min()), "max": _jsonable(s.max())})
        else:
            info["top_values"] = _jsonable(s.astype(str).value_counts().head(8).to_dict())
        cols.append(info)
    return {"rows": len(df), "columns": cols, "sample": _records(df, 5), "provenance": prov}


def op_describe(p):
    df, prov = load_dataset(p["dataset"])
    col = p["column"]
    by = p.get("group_by") or []

    def desc(s):
        s = s.dropna()
        if pd.api.types.is_numeric_dtype(s):
            mode = s.mode()
            return {"count": int(s.count()), "mean": s.mean(), "median": s.median(), "mode": mode.iloc[0] if len(mode) else None,
                    "std": s.std(), "variance": s.var(), "min": s.min(), "max": s.max(),
                    "p25": s.quantile(.25), "p75": s.quantile(.75), "p90": s.quantile(.9), "p95": s.quantile(.95),
                    "ci95_mean": list(stats.t.interval(0.95, len(s) - 1, loc=s.mean(), scale=stats.sem(s))) if len(s) > 1 else None}
        vc = s.astype(str).value_counts()
        return {"count": int(s.count()), "frequencies": vc.head(30).to_dict(), "share": (vc / vc.sum()).head(30).to_dict()}

    if by:
        out = [{**{c: _jsonable(k) for c, k in zip(by, key if isinstance(key, tuple) else (key,))}, **_jsonable(desc(g[col]))}
               for key, g in df.groupby(by, observed=True)]
    else:
        out = _jsonable(desc(df[col]))
    return {"column": col, "group_by": by, "statistics": out, "provenance": prov}


def op_metric_by(p):
    df, prov = load_dataset(p["dataset"])
    metric, by = p["metric"], list(p.get("group_by") or [])
    if p.get("period"):
        df = df.assign(period=_period_col(df, p["date_column"], p["period"]))
        by = ["period"] + by
    rows = _grouped(df, metric, by) if by else [dict(zip(["numerator", "denominator"], _metric_parts(df, metric)))]
    if not by:
        rows[0]["value"] = _metric_value(rows[0]["numerator"], rows[0]["denominator"])
    return {"metric": metric, "group_by": by, "rows": _jsonable(rows), "provenance": prov,
            "method": "Aggregated numerator / denominator per group" if _is_proportion(metric) else f"{metric['type']} per group"}


def _two_proportion_test(x1, n1, x2, n2):
    if min(n1, n2) == 0:
        return None
    p1, p2 = x1 / n1, x2 / n2
    pooled = (x1 + x2) / (n1 + n2)
    se = math.sqrt(pooled * (1 - pooled) * (1 / n1 + 1 / n2))
    z = (p1 - p2) / se if se else 0.0
    pval = 2 * (1 - stats.norm.cdf(abs(z)))
    se_diff = math.sqrt(p1 * (1 - p1) / n1 + p2 * (1 - p2) / n2)
    return {"z": z, "p_value": pval, "ci95_difference": [p1 - p2 - 1.96 * se_diff, p1 - p2 + 1.96 * se_diff],
            "significant_at_5pct": pval < 0.05}


def _select_periods(periods, current, previous):
    periods = sorted(periods)
    if not periods:
        raise ValueError("No data in the selected range")
    cur = current or periods[-1]
    if previous:
        prev = previous
    else:
        idx = periods.index(cur)
        if idx == 0:
            raise ValueError("No earlier period to compare with")
        prev = periods[idx - 1]
    return cur, prev


def op_compare_periods(p):
    df, prov = load_dataset(p["dataset"])
    metric, freq = p["metric"], p.get("period", "M")
    df = df.assign(_period=_period_col(df, p["date_column"], freq))
    cur, prev = _select_periods(df["_period"].dropna().unique().tolist(), p.get("current"), p.get("previous"))
    n_cur, d_cur = _metric_parts(df[df["_period"] == cur], metric)
    n_prev, d_prev = _metric_parts(df[df["_period"] == prev], metric)
    v_cur, v_prev = _metric_value(n_cur, d_cur), _metric_value(n_prev, d_prev)
    result = {"current_period": cur, "previous_period": prev, "current": {"value": v_cur, "numerator": n_cur, "denominator": d_cur},
              "previous": {"value": v_prev, "numerator": n_prev, "denominator": d_prev},
              "absolute_change": (v_cur - v_prev) if None not in (v_cur, v_prev) else None,
              "relative_change": ((v_cur - v_prev) / v_prev) if v_prev not in (None, 0) and v_cur is not None else None,
              "provenance": prov}
    if _is_proportion(metric):
        result["significance"] = _two_proportion_test(n_cur, d_cur, n_prev, d_prev)
        result["method"] = "Two-proportion z-test (current vs previous period)"
    # Year-over-year when available.
    try:
        yoy = str(pd.Period(cur, freq) - 12) if freq == "M" else None
        if yoy and (df["_period"] == yoy).any():
            n_y, d_y = _metric_parts(df[df["_period"] == yoy], metric)
            result["year_over_year"] = {"period": yoy, "value": _metric_value(n_y, d_y)}
    except Exception:
        pass
    return _jsonable(result)


def op_segment_change(p):
    """Which segments explain the change between two periods (rate vs mix decomposition)."""
    df, prov = load_dataset(p["dataset"])
    metric, freq = p["metric"], p.get("period", "M")
    if not _is_proportion(metric):
        raise ValueError("segment_change requires a ratio or failure_rate metric")
    df = df.assign(_period=_period_col(df, p["date_column"], freq))
    cur, prev = _select_periods(df["_period"].dropna().unique().tolist(), p.get("current"), p.get("previous"))
    n_c, d_c = _metric_parts(df[df["_period"] == cur], metric)
    n_p, d_p = _metric_parts(df[df["_period"] == prev], metric)
    total_change = n_c / d_c - n_p / d_p if d_c and d_p else None
    out = {}
    for dim in p["dimensions"]:
        rows = []
        for seg, g in df.groupby(dim, observed=True):
            nc, dc = _metric_parts(g[g["_period"] == cur], metric)
            np_, dp = _metric_parts(g[g["_period"] == prev], metric)
            rc, rp = (nc / dc if dc else 0.0), (np_ / dp if dp else 0.0)
            wc, wp = (dc / d_c if d_c else 0.0), (dp / d_p if d_p else 0.0)
            rate_effect = wp * (rc - rp)
            mix_effect = (wc - wp) * rc
            contribution = rate_effect + mix_effect
            sig = _two_proportion_test(nc, dc, np_, dp) if dc and dp else None
            rows.append({"segment": _jsonable(seg), "current_rate": rc, "previous_rate": rp, "current_volume": dc,
                         "previous_volume": dp, "current_failures": nc, "rate_effect": rate_effect, "mix_effect": mix_effect,
                         "contribution": contribution,
                         "share_of_change": (contribution / total_change) if total_change else None,
                         "p_value": sig["p_value"] if sig else None})
        rows.sort(key=lambda r: r["contribution"], reverse=True)
        out[dim] = rows
    return _jsonable({"current_period": cur, "previous_period": prev, "total_change": total_change, "segments": out,
                      "method": "Change decomposition: contribution = previous share × rate change + share change × current rate",
                      "provenance": prov})


def _series(df, p):
    metric, freq = p["metric"], p.get("frequency", "D")
    s = df.set_index(p["date_column"]).sort_index()
    rows = []
    for period, g in s.groupby(pd.Grouper(freq=freq)):
        if len(g) == 0:
            continue
        num, den = _metric_parts(g.reset_index(), metric)
        rows.append((period, _metric_value(num, den), num, den))
    return pd.DataFrame(rows, columns=["period", "value", "numerator", "denominator"]).dropna(subset=["value"])


def op_anomalies(p):
    df, prov = load_dataset(p["dataset"])
    ts = _series(df, p)
    method, threshold = p.get("method", "zscore"), float(p.get("threshold", 3.0))
    v = ts["value"].astype(float)
    if method == "iqr":
        q1, q3 = v.quantile(.25), v.quantile(.75)
        iqr = q3 - q1
        lo, hi = q1 - threshold * iqr, q3 + threshold * iqr
        flags = (v < lo) | (v > hi)
        score = (v - v.median()) / (iqr or 1)
        desc = f"IQR rule (outside Q1−{threshold}·IQR, Q3+{threshold}·IQR)"
    else:
        window = int(p.get("window", 14))
        base_mean = v.rolling(window, min_periods=max(3, window // 2)).mean().shift(1)
        base_std = v.rolling(window, min_periods=max(3, window // 2)).std().shift(1)
        score = (v - base_mean) / base_std.replace(0, np.nan)
        flags = score.abs() > threshold
        desc = f"Rolling z-score vs previous {window} periods, |z| > {threshold}"
    ts = ts.assign(score=score, anomaly=flags.fillna(False))
    anomalies = ts[ts["anomaly"]]
    return _jsonable({"method": desc, "series": _records(ts, 2000), "anomalies": _records(anomalies, 200),
                      "anomaly_count": int(len(anomalies)), "provenance": prov})


def op_trend(p):
    df, prov = load_dataset(p["dataset"])
    ts = _series(df, p)
    x = np.arange(len(ts))
    res = stats.linregress(x, ts["value"].astype(float)) if len(ts) > 2 else None
    return _jsonable({"series": _records(ts, 2000),
                      "linear_trend": {"slope_per_period": res.slope, "p_value": res.pvalue, "r_squared": res.rvalue ** 2,
                                       "intercept": res.intercept} if res else None,
                      "method": "Ordinary least squares on period index", "provenance": prov})


def op_forecast(p):
    from statsmodels.tsa.holtwinters import ExponentialSmoothing
    df, prov = load_dataset(p["dataset"])
    ts = _series(df, p)
    horizon = int(p.get("horizon", 7))
    y = ts["value"].astype(float).reset_index(drop=True)
    if len(y) < 6:
        raise ValueError("At least 6 periods are needed to forecast")
    seasonal = int(p["seasonal_periods"]) if p.get("seasonal_periods") and len(y) >= 2 * int(p["seasonal_periods"]) else None
    model = ExponentialSmoothing(y, trend="add", seasonal="add" if seasonal else None, seasonal_periods=seasonal).fit()
    fc = model.forecast(horizon)
    resid_std = float(np.std(model.resid, ddof=1))
    last = pd.Timestamp(ts["period"].iloc[-1])
    freq = p.get("frequency", "D")
    dates = pd.date_range(last, periods=horizon + 1, freq=freq)[1:]
    rows = [{"period": d, "forecast": f, "lower95": f - 1.96 * resid_std * math.sqrt(i + 1), "upper95": f + 1.96 * resid_std * math.sqrt(i + 1)}
            for i, (d, f) in enumerate(zip(dates, fc))]
    return _jsonable({"history": _records(ts, 2000), "forecast": rows,
                      "method": f"Holt-Winters exponential smoothing (additive trend{', seasonal ' + str(seasonal) if seasonal else ''}); "
                                "95% interval from residual standard deviation", "provenance": prov})


def op_pareto(p):
    df, prov = load_dataset(p["dataset"])
    cat = p["category_column"]
    value_col = p.get("value_column")
    agg = df.groupby(cat, observed=True)[value_col].sum() if value_col else df.groupby(cat, observed=True).size()
    agg = agg.sort_values(ascending=False)
    total = float(agg.sum())
    cum = agg.cumsum() / total if total else agg * 0
    rows = [{"category": _jsonable(k), "value": float(v), "share": float(v) / total if total else None, "cumulative_share": float(c)}
            for (k, v), c in zip(agg.items(), cum)]
    vital = [r["category"] for r in rows if r["cumulative_share"] - (r["share"] or 0) < 0.8]
    return _jsonable({"rows": rows[:100], "total": total, "vital_few": vital,
                      "method": "Pareto: categories sorted by contribution; vital few reach 80% cumulatively", "provenance": prov})


def op_correlation(p):
    df, prov = load_dataset(p["dataset"])
    cols = p["columns"]
    method = p.get("method", "pearson")
    out = []
    for i, a in enumerate(cols):
        for b in cols[i + 1:]:
            sub = df[[a, b]].dropna()
            if len(sub) < 3:
                continue
            r, pv = (stats.pearsonr if method == "pearson" else stats.spearmanr)(sub[a], sub[b])
            out.append({"x": a, "y": b, "r": float(r), "p_value": float(pv), "n": int(len(sub))})
    return _jsonable({"method": f"{method.title()} correlation", "pairs": out,
                      "note": "Correlation does not establish causation.", "provenance": prov})


def op_regression(p):
    import statsmodels.api as sm
    df, prov = load_dataset(p["dataset"])
    y, xs = p["y"], p["x"]
    sub = pd.get_dummies(df[[y] + xs].dropna(), drop_first=True, dtype=float)
    model = sm.OLS(sub[y], sm.add_constant(sub.drop(columns=[y]))).fit()
    coefs = [{"term": k, "coefficient": float(model.params[k]), "p_value": float(model.pvalues[k]),
              "ci95": [float(v) for v in model.conf_int().loc[k]]} for k in model.params.index]
    return _jsonable({"r_squared": model.rsquared, "adj_r_squared": model.rsquared_adj, "n": int(model.nobs),
                      "coefficients": coefs, "method": "Ordinary least squares", "provenance": prov,
                      "note": "Associations only; regression does not prove causation."})


# --------------------------------------------------------------------------- charts

def op_chart(p):
    import plotly.graph_objects as go

    spec = p["spec"]
    out_dir = p["output_dir"]
    os.makedirs(out_dir, exist_ok=True)
    data = pd.DataFrame(spec["data"])
    kind = spec["type"]
    x, y, color = spec.get("x"), spec.get("y"), spec.get("color")
    fig = go.Figure()
    palette = ["#3B5BDB", "#E8590C", "#2F9E44", "#AE3EC9", "#1098AD", "#F08C00", "#C2255C", "#5C940D"]
    groups = [(None, data)] if not color else list(data.groupby(color, sort=False))
    for i, (name, g) in enumerate(groups):
        c = palette[i % len(palette)]
        label = str(name) if name is not None else spec.get("series_name", y)
        if kind == "bar":
            fig.add_bar(x=g[x], y=g[y], name=label, marker_color=c)
        elif kind in ("line", "area"):
            fig.add_scatter(x=g[x], y=g[y], name=label, mode="lines+markers", line=dict(color=c, width=2.5),
                            fill="tozeroy" if kind == "area" else None)
        elif kind == "scatter":
            fig.add_scatter(x=g[x], y=g[y], name=label, mode="markers", marker=dict(color=c, size=9))
    if kind in ("pie", "donut"):
        fig.add_pie(labels=data[x], values=data[y], hole=0.5 if kind == "donut" else 0, marker=dict(colors=palette), sort=False)
    elif kind == "histogram":
        fig.add_histogram(x=data[x], marker_color=palette[0], nbinsx=spec.get("bins"))
    elif kind == "heatmap":
        pivot = data.pivot_table(index=spec["y"], columns=spec["x"], values=spec["value"], aggfunc="sum")
        fig.add_heatmap(z=pivot.values, x=[str(c) for c in pivot.columns], y=[str(i) for i in pivot.index], colorscale="Blues")
    elif kind == "kpi":
        fig.add_indicator(mode="number+delta", value=spec["value"], delta=dict(reference=spec.get("reference"), relative=True),
                          number=dict(suffix=spec.get("suffix", "")), title=dict(text=spec.get("kpi_label", "")))
    if spec.get("band"):  # forecast interval
        b = pd.DataFrame(spec["band"])
        fig.add_scatter(x=list(b[x]) + list(b[x])[::-1], y=list(b["upper"]) + list(b["lower"])[::-1], fill="toself",
                        fillcolor="rgba(59,91,219,0.15)", line=dict(color="rgba(0,0,0,0)"), name="95% interval")
    for m in spec.get("highlight", []) or []:
        fig.add_scatter(x=[m["x"]], y=[m["y"]], mode="markers", marker=dict(color="#E03131", size=13, symbol="circle-open", line=dict(width=3)),
                        name=m.get("label", "Anomaly"), showlegend=True)
    if spec.get("y_format") == "percent":
        fig.update_yaxes(tickformat=".1%")
    subtitle = " · ".join(t for t in [spec.get("period"), f"Unit: {spec['units']}" if spec.get("units") else None] if t)
    footer = " · ".join(t for t in [f"Source: {spec.get('source')}" if spec.get("source") else None,
                                    spec.get("methodology"), spec.get("notes")] if t)
    fig.update_layout(
        title=dict(text=f"<b>{spec.get('title', '')}</b>" + (f"<br><sup>{subtitle}</sup>" if subtitle else ""), x=0.02),
        xaxis_title=spec.get("x_label"), yaxis_title=spec.get("y_label"), template="plotly_white",
        font=dict(family="Helvetica Neue, Arial", size=14), margin=dict(l=70, r=30, t=90, b=110), width=1100, height=620,
        legend=dict(orientation="h", y=-0.18), barmode=spec.get("barmode", "group"),
        annotations=[dict(text=footer, xref="paper", yref="paper", x=0, y=-0.30, showarrow=False, align="left",
                          font=dict(size=11, color="#666"))] if footer else [])
    base = os.path.join(out_dir, spec.get("file_name", "chart"))
    fig.write_html(base + ".html", include_plotlyjs="directory", full_html=True)
    exports = {"html": base + ".html"}
    for fmt in spec.get("formats", ["png", "svg"]):
        try:
            fig.write_image(f"{base}.{fmt}", scale=2 if fmt == "png" else 1)
            exports[fmt] = f"{base}.{fmt}"
        except Exception as e:  # static export needs a local Chrome; HTML always works
            exports[f"{fmt}_error"] = str(e)[:200]
    if spec.get("export_csv", True):
        data.to_csv(base + ".csv", index=False)
        exports["csv"] = base + ".csv"
    return {"files": exports}


# --------------------------------------------------------------------------- reports

def op_write_docx(p):
    from docx import Document
    from docx.shared import Inches
    doc = Document()
    for block in p["blocks"]:
        t = block["type"]
        if t == "heading":
            doc.add_heading(block["text"], level=block.get("level", 1))
        elif t == "paragraph":
            para = doc.add_paragraph(block["text"])
            if block.get("style") == "note":
                para.runs[0].italic = True
        elif t == "bullets":
            for item in block["items"]:
                doc.add_paragraph(item, style="List Bullet")
        elif t == "table":
            rows = block["rows"]
            table = doc.add_table(rows=len(rows), cols=len(rows[0]))
            table.style = "Light Grid Accent 1"
            for i, r in enumerate(rows):
                for j, v in enumerate(r):
                    table.cell(i, j).text = str(v)
        elif t == "image" and os.path.exists(block["path"]):
            doc.add_picture(block["path"], width=Inches(6.3))
            if block.get("caption"):
                doc.add_paragraph(block["caption"]).runs[0].italic = True
        elif t == "page_break":
            doc.add_page_break()
    doc.save(p["path"])
    return {"path": p["path"]}


def op_write_xlsx(p):
    from openpyxl import Workbook
    from openpyxl.styles import Font, PatternFill
    wb = Workbook()
    wb.remove(wb.active)
    for sheet in p["sheets"]:
        ws = wb.create_sheet(sheet["name"][:31])
        for i, row in enumerate(sheet["rows"]):
            ws.append([_jsonable(v) for v in row])
            if i == 0:
                for cell in ws[1]:
                    cell.font = Font(bold=True, color="FFFFFF")
                    cell.fill = PatternFill("solid", fgColor="3B5BDB")
        for col in ws.columns:
            ws.column_dimensions[col[0].column_letter].width = min(60, max(10, max(len(str(c.value or "")) for c in col) + 2))
    wb.save(p["path"])
    return {"path": p["path"]}


def op_write_pdf(p):
    from reportlab.lib import colors
    from reportlab.lib.pagesizes import A4
    from reportlab.lib.styles import getSampleStyleSheet
    from reportlab.lib.units import cm
    from reportlab.platypus import Image, PageBreak, Paragraph, SimpleDocTemplate, Spacer, Table, TableStyle
    from xml.sax.saxutils import escape

    styles = getSampleStyleSheet()
    story = []
    for block in p["blocks"]:
        t = block["type"]
        if t == "heading":
            story.append(Paragraph(escape(block["text"]), styles["Title" if block.get("level", 1) == 0 else f"Heading{min(3, block.get('level', 1))}"]))
        elif t == "paragraph":
            story.append(Paragraph(escape(block["text"]).replace("\n", "<br/>"), styles["Italic" if block.get("style") == "note" else "BodyText"]))
            story.append(Spacer(1, 4))
        elif t == "bullets":
            for item in block["items"]:
                story.append(Paragraph("• " + escape(item), styles["BodyText"]))
            story.append(Spacer(1, 4))
        elif t == "table":
            data = [[Paragraph(escape(str(v)), styles["BodyText"]) for v in r] for r in block["rows"]]
            tbl = Table(data, repeatRows=1)
            tbl.setStyle(TableStyle([("BACKGROUND", (0, 0), (-1, 0), colors.HexColor("#3B5BDB")),
                                     ("TEXTCOLOR", (0, 0), (-1, 0), colors.white),
                                     ("GRID", (0, 0), (-1, -1), 0.4, colors.HexColor("#CED4DA")),
                                     ("VALIGN", (0, 0), (-1, -1), "TOP")]))
            story.extend([tbl, Spacer(1, 8)])
        elif t == "image" and os.path.exists(block["path"]):
            story.append(Image(block["path"], width=17 * cm, height=17 * cm * 620 / 1100))
            if block.get("caption"):
                story.append(Paragraph(escape(block["caption"]), styles["Italic"]))
        elif t == "page_break":
            story.append(PageBreak())
    SimpleDocTemplate(p["path"], pagesize=A4, title=p.get("title", "MeetMind report"), author="MeetMind AI",
                      leftMargin=2 * cm, rightMargin=2 * cm, topMargin=2 * cm, bottomMargin=2 * cm).build(story)
    return {"path": p["path"]}


def op_write_pptx(p):
    from pptx import Presentation
    from pptx.util import Inches, Pt
    prs = Presentation()
    prs.slide_width, prs.slide_height = Inches(13.333), Inches(7.5)
    for s in p["slides"]:
        if s.get("layout") == "title":
            slide = prs.slides.add_slide(prs.slide_layouts[0])
            slide.shapes.title.text = s["title"]
            slide.placeholders[1].text = s.get("subtitle", "")
            continue
        slide = prs.slides.add_slide(prs.slide_layouts[5])
        slide.shapes.title.text = s["title"]
        top = Inches(1.5)
        if s.get("image") and os.path.exists(s["image"]):
            slide.shapes.add_picture(s["image"], Inches(0.6), top, width=Inches(7.6))
            left, width = Inches(8.4), Inches(4.4)
        else:
            left, width = Inches(0.8), Inches(11.7)
        if s.get("bullets"):
            box = slide.shapes.add_textbox(left, top, width, Inches(5.2)).text_frame
            box.word_wrap = True
            for i, b in enumerate(s["bullets"]):
                para = box.paragraphs[0] if i == 0 else box.add_paragraph()
                para.text = "• " + b
                para.font.size = Pt(16)
        if s.get("notes"):
            slide.notes_slide.notes_text_frame.text = s["notes"]
        if s.get("footer"):
            f = slide.shapes.add_textbox(Inches(0.6), Inches(6.9), Inches(12), Inches(0.4)).text_frame
            f.text = s["footer"]
            f.paragraphs[0].font.size = Pt(10)
    prs.save(p["path"])
    return {"path": p["path"]}


# --------------------------------------------------------------------------- loop

OPS = {name[3:]: fn for name, fn in globals().items() if name.startswith("op_")}


def handle(req: dict) -> dict:
    try:
        op = OPS.get(req.get("op"))
        if op is None:
            raise ValueError(f"Unknown operation {req.get('op')}")
        result = op(req.get("params") or {})
        return {"id": req.get("id"), "ok": True, "result": _jsonable(result)}
    except Exception as e:  # report, never crash the worker
        return {"id": req.get("id"), "ok": False, "error": f"{type(e).__name__}: {e}",
                "trace": traceback.format_exc(limit=3)}


def main():
    sys.stdout.write(json.dumps({"ready": True, "ops": sorted(OPS)}) + "\n")
    sys.stdout.flush()
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError as e:
            resp = {"id": None, "ok": False, "error": f"Invalid JSON: {e}"}
        else:
            resp = handle(req)
        sys.stdout.write(json.dumps(resp, default=str) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()

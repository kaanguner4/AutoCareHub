#!/usr/bin/env python3
"""Checks of seed/generate.py that need no database.

    seed/.venv/bin/python seed/test_generate.py              # all cases, in parallel
    seed/.venv/bin/python seed/test_generate.py --jobs 1     # one after the other (less memory)

- default: the output without --as-of still has the contents recorded in seed/default_output.sha256
  (checksums of the uncompressed files, made with the test password below);
- one case per as-of day: rows of the default data are kept, nothing closed lies after the day, keys and
  statuses fit together, and the patterns of the data go on.
"""
from __future__ import annotations

import argparse
import gzip
import hashlib
import os
import subprocess
import sys
import tempfile
import time
from collections import Counter, defaultdict
from concurrent.futures import ProcessPoolExecutor
from datetime import date, timedelta
from pathlib import Path

SEED_DIR = Path(__file__).resolve().parent
GOLDEN = SEED_DIR / "default_output.sha256"
TEST_PASSWORD = "seed-test-password"        # not a secret: only for these files, never loaded anywhere
DATA_END = "2026-11-15 18:00:00+03"
AS_OF_DAYS = ("2027-01-01", "2026-12-10", "2027-01-31")      # the presentation day and both ends of the range
OVERDUE_CUSTOMERS = 3
N = r"\N"

# child table, column -> parent table (every foreign key of db/schema.sql; parents are keyed by id)
FOREIGN_KEYS = [
    ("branches", "manager_employee_id", "employees"), ("employees", "branch_id", "branches"),
    ("app_users", "customer_id", "customers"), ("app_users", "employee_id", "employees"),
    ("vehicles", "customer_id", "customers"), ("service_prices", "service_id", "service_catalog"),
    ("part_suppliers", "part_id", "parts"), ("part_suppliers", "supplier_id", "suppliers"),
    ("appointments", "customer_id", "customers"), ("appointments", "vehicle_id", "vehicles"),
    ("appointments", "branch_id", "branches"), ("appointment_services", "appointment_id", "appointments"),
    ("appointment_services", "service_id", "service_catalog"), ("work_orders", "appointment_id", "appointments"),
    ("work_orders", "branch_id", "branches"), ("work_orders", "vehicle_id", "vehicles"),
    ("work_orders", "advisor_employee_id", "employees"), ("work_order_items", "work_order_id", "work_orders"),
    ("work_order_items", "service_id", "service_catalog"), ("work_order_items", "part_id", "parts"),
    ("work_order_items", "technician_employee_id", "employees"), ("invoices", "work_order_id", "work_orders"),
    ("invoices", "customer_id", "customers"), ("invoices", "branch_id", "branches"),
    ("payments", "invoice_id", "invoices"), ("purchase_orders", "supplier_id", "suppliers"),
    ("purchase_orders", "branch_id", "branches"), ("purchase_order_lines", "purchase_order_id", "purchase_orders"),
    ("purchase_order_lines", "part_id", "parts"), ("stock_levels", "branch_id", "branches"),
    ("stock_levels", "part_id", "parts"), ("stock_movements", "branch_id", "branches"),
    ("stock_movements", "part_id", "parts"), ("stock_movements", "work_order_item_id", "work_order_items"),
    ("stock_movements", "purchase_order_id", "purchase_orders"), ("reviews", "work_order_id", "work_orders"),
    ("reviews", "customer_id", "customers"), ("reviews", "branch_id", "branches"),
]
# Columns of default rows that time may change, and which default rows may change at all.
MAY_CHANGE = {
    "appointments": ({"status"}, lambda r: r["scheduled_for"] > DATA_END),
    "work_orders": ({"closed_at", "status"}, lambda r: r["closed_at"] == N),
    "invoices": ({"status"}, lambda r: r["status"] in ("unpaid", "partially_paid")),
    "purchase_orders": ({"received_at", "status"}, lambda r: r["status"] == "ordered"),
    "service_prices": ({"valid_to"}, lambda r: r["valid_to"] == N),
    "parts": ({"unit_cost_try", "unit_price_try"}, lambda r: True),
    "stock_levels": ({"on_hand", "updated_at"}, lambda r: True),
}
# Time columns that must not lie after "now".
PAST_COLUMNS = [
    ("customers", "created_at"), ("app_users", "created_at"), ("vehicles", "created_at"),
    ("appointments", "requested_at"), ("work_orders", "opened_at"), ("work_orders", "closed_at"),
    ("invoices", "issued_at"), ("payments", "paid_at"), ("reviews", "created_at"),
    ("purchase_orders", "ordered_at"), ("purchase_orders", "received_at"),
    ("stock_movements", "moved_at"), ("stock_levels", "updated_at"),
]


def generate(out: Path, as_of: str | None) -> None:
    command = [sys.executable, str(SEED_DIR / "generate.py"), "--out", str(out)]
    if as_of:
        command += ["--as-of", as_of]
    subprocess.run(command, check=True, stdout=subprocess.DEVNULL, env={**os.environ, "SEED_DEMO_PASSWORD": TEST_PASSWORD})


def checksums(out: Path) -> dict[str, str]:
    found = {"manifest.tsv": hashlib.sha256((out / "manifest.tsv").read_bytes()).hexdigest()}
    for path in out.glob("*.copy.gz"):
        with gzip.open(path) as f:
            found[path.name.removesuffix(".gz")] = hashlib.file_digest(f, "sha256").hexdigest()
    return found


class Data:
    """The tables of one output directory: lists of tuples of strings, and column positions."""

    def __init__(self, out: Path) -> None:
        self.columns, self.rows = {}, {}
        for line in (out / "manifest.tsv").read_text().splitlines():
            table, columns, file, count = line.split("\t")
            self.columns[table] = {c: i for i, c in enumerate(columns.split(","))}
            with gzip.open(out / file, "rt", encoding="utf-8", newline="\n") as f:
                self.rows[table] = [tuple(row.rstrip("\n").split("\t")) for row in f]
            assert len(self.rows[table]) == int(count), f"{table}: manifest row count"

    def column(self, table: str, column: str) -> list[str]:
        i = self.columns[table][column]
        return [r[i] for r in self.rows[table]]

    def select(self, table: str, *columns: str):
        idx = [self.columns[table][c] for c in columns]
        return ([r[i] for i in idx] for r in self.rows[table])


def cents(amount: str) -> int:
    return int(amount.replace(".", ""))


class Checks:
    def __init__(self) -> None:
        self.failed, self.passed = [], 0

    def __call__(self, ok, what: str, detail="") -> None:
        if ok:
            self.passed += 1
        else:
            self.failed.append(f"{what}: {str(detail)[:300]}")


def check_default(default: Path) -> tuple[list[str], int, str]:
    check = Checks()
    expected = dict(reversed(line.split("  ")) for line in GOLDEN.read_text().splitlines())
    found = checksums(default)
    check(found.keys() == expected.keys(), "same files", found.keys() ^ expected.keys())
    for name in expected:
        check(found.get(name) == expected[name], f"default content of {name}")
    check(not (default / "as_of").exists(), "no as_of file by default")
    for bad in ("2026-12-09", "2027-02-01", "tomorrow"):
        result = subprocess.run([sys.executable, str(SEED_DIR / "generate.py"), "--as-of", bad, "--out",
                                 str(default.parent / "refused")], capture_output=True)
        check(result.returncode == 2, f"--as-of {bad} is refused", result.returncode)
    return check.failed, check.passed, f"{len(expected)} checksums"


def check_as_of(default: Path, as_of: str) -> tuple[list[str], int, str]:
    check = Checks()
    out = default.parent / as_of
    generate(out, as_of)
    old, new = Data(default), Data(out)
    day = date.fromisoformat(as_of)
    now = f"{as_of} 12:00:00+03"
    check((out / "as_of").read_text().strip() == as_of, "as_of file")

    # --- default rows are kept
    changed_rows = {}
    for table, rows in old.rows.items():
        after = new.rows[table]
        columns = list(old.columns[table])
        allowed, may = MAY_CHANGE.get(table, (set(), lambda r: False))
        changed = [(a, b) for a, b in zip(rows, after) if a != b]
        changed_rows[table] = len(changed)
        check(len(after) >= len(rows), f"{table}: no row lost")
        bad = [a for a, b in changed
               if not may(dict(zip(columns, a))) or {c for c, x, y in zip(columns, a, b) if x != y} - allowed]
        check(not bad, f"{table}: default rows keep their values", bad[:2])

    # --- keys
    ids = {}
    for table, columns in new.columns.items():
        if "id" in columns:
            values = new.column(table, "id")
            ids[table] = set(values)
            check(values == [str(i + 1) for i in range(len(values))], f"{table}: ids 1..n without gap")
    for child, column, parent in FOREIGN_KEYS:
        missing = set(new.column(child, column)) - ids[parent] - {N}
        check(not missing, f"foreign key {child}.{column}", sorted(missing)[:3])
    for table, column in (("customers", "email"), ("app_users", "email"), ("vehicles", "plate")):
        values = new.column(table, column)
        check(len(values) == len(set(values)), f"{table}.{column} is unique")
    pairs = list(zip(new.column("appointment_services", "appointment_id"), new.column("appointment_services", "service_id")))
    check(len(pairs) == len(set(pairs)), "appointment_services has no double row")

    # --- nothing of the past lies after "now"
    for table, column in PAST_COLUMNS:
        latest = max(v for v in new.column(table, column) if v != N)
        check(latest <= now, f"{table}.{column} ends on the as-of day", latest)

    # --- appointments
    today, future, statuses_after, statuses_before, after_default = Counter(), Counter(), set(), set(), 0
    created = dict(new.select("customers", "id", "created_at"))
    vehicle = {i: (c, t) for i, c, t in new.select("vehicles", "id", "customer_id", "created_at")}
    for appt_id, cust, veh, requested, scheduled, status in new.select(
            "appointments", "id", "customer_id", "vehicle_id", "requested_at", "scheduled_for", "status"):
        (statuses_after if scheduled > now else statuses_before).add(status)
        if scheduled[:10] == as_of:
            today["over" if scheduled <= now else "to come"] += 1
        elif scheduled > now:
            future[(date.fromisoformat(scheduled[:10]) - day).days] += 1
        if requested > scheduled or requested < created[cust] or requested < vehicle[veh][1] or vehicle[veh][0] != cust:
            after_default += 1
    check(statuses_after == {"pending", "confirmed"}, "later appointments are pending or confirmed", statuses_after)
    check(statuses_before == {"completed", "cancelled", "no_show"}, "earlier appointments have an outcome", statuses_before)
    check(after_default == 0, "requested before the visit, by a known customer for an own vehicle", after_default)
    if day.weekday() != 6:
        check(today["over"] > 0 and today["to come"] > 0, "the as-of day is mixed", today)
    check(max(future) <= 30, "nothing booked more than 30 days ahead", max(future))
    weeks = [sum(future[k] for k in range(1 + 7 * w, 8 + 7 * w)) for w in range(4)]
    check(all(a > b > 0 for a, b in zip(weeks, weeks[1:])), "bookings thin out week by week", weeks)

    # --- work orders and their appointments
    open_orders, done, opened_on = [], set(), {}
    order_of_appointment = {}
    for wo, appt, opened, closed, status in new.select("work_orders", "id", "appointment_id", "opened_at", "closed_at", "status"):
        opened_on[wo] = opened[:10]
        if appt != N:
            order_of_appointment[appt] = wo
        if (closed == N) != (status in ("open", "in_progress", "waiting_parts")) or (closed != N and closed < opened):
            check(False, "work order status fits closed_at", wo)
        if closed == N:
            open_orders.append(opened[:10])
        elif status == "done":
            done.add(wo)
    completed = {a for a, s in new.select("appointments", "id", "status") if s == "completed"}
    check(completed == set(order_of_appointment), "completed appointments have exactly one work order",
          len(completed ^ set(order_of_appointment)))
    check(len(open_orders) >= 10, "some work orders of the last days are still open", len(open_orders))
    check(min(open_orders) >= str(day - timedelta(days=21)), "no old work order is still open", min(open_orders))
    labor = defaultdict(set)
    for wo, kind, service in new.select("work_order_items", "work_order_id", "item_type", "service_id"):
        if kind == "labor":
            labor[wo].add(service)
    booked = defaultdict(set)
    for appt, service in pairs:
        booked[appt].add(service)
    check(ids["appointments"] == set(booked), "every appointment has services")
    wrong = [a for a, wo in order_of_appointment.items() if wo in labor and labor[wo] != booked[a]]
    check(not wrong, "services of a visit = labour lines of its work order", wrong[:3])

    # --- invoices and payments
    paid = Counter()
    for inv, amount in new.select("payments", "invoice_id", "amount_try"):
        paid[inv] += cents(amount)
    live, overdue_customers, wrong = Counter(), set(), []
    for inv, wo, cust, due, total, status in new.select("invoices", "id", "work_order_id", "customer_id", "due_on",
                                                        "total_try", "status"):
        total = cents(total)
        if status == "void":
            continue
        live[wo] += 1
        expected = ("paid" if paid[inv] == total else "overdue" if due < as_of else
                    "partially_paid" if paid[inv] else "unpaid")
        if status != expected or paid[inv] > total:
            wrong.append((inv, status, expected))
        if status == "overdue":
            overdue_customers.add(cust)
    check(not wrong, "invoice status fits its payments and due date", wrong[:3])
    check(set(live) == done and set(live.values()) == {1}, "every done work order has one live invoice",
          len(set(live) ^ done))
    check(len(overdue_customers) == OVERDUE_CUSTOMERS, "three customers are overdue", overdue_customers)

    # --- prices
    prices = defaultdict(list)
    for service, start, end, price in new.select("service_prices", "service_id", "valid_from", "valid_to", "list_price_try"):
        prices[service].append((start, end, cents(price)))
    for service, rows in prices.items():
        gaps = [1 for a, b in zip(rows, rows[1:]) if date.fromisoformat(a[1]) + timedelta(days=1) != date.fromisoformat(b[0])]
        if gaps:
            check(False, "price periods follow each other", service)
        if rows[-1][0] == "2027-01-01" and not 1.25 <= rows[-1][2] / rows[-2][2] <= 1.50:
            check(False, "2027 prices rise by 25-50 %", (service, rows[-2:]))
    current = {s for s, rows in prices.items() if rows[-1][1] == N}
    check(current == {s for s, active in new.select("service_catalog", "id", "active") if active == "t"},
          "active services have a current price")
    starts = {rows[-1][0] for rows in prices.values() if rows[-1][1] == N}
    check(starts == {"2027-01-01"}, "the 2027 list exists once January is in sight", starts)

    # --- stock
    ledger = Counter()
    for branch, part, qty in new.select("stock_movements", "branch_id", "part_id", "qty"):
        ledger[(branch, part)] += int(qty)
    levels = {(b, p): int(q) for b, p, q in new.select("stock_levels", "branch_id", "part_id", "on_hand")}
    check(all(ledger[k] == q >= 0 for k, q in levels.items()), "stock levels = sum of movements, none negative")
    late = [p for p, s, o, r in new.select("purchase_orders", "id", "status", "ordered_at", "received_at")
            if s == "ordered" and o < str(day - timedelta(days=14))]
    check(not late, "no purchase order is on its way for more than two weeks", late[:3])
    reorder = dict(new.select("parts", "id", "reorder_point"))
    below = sum(q < int(reorder[p]) for (_, p), q in levels.items())
    check(25 <= below <= 60, "about 30 pairs below the reorder point", below)

    # --- patterns: labour lines per working day and month
    category = dict(new.select("service_catalog", "id", "category"))
    name = dict(new.select("service_catalog", "id", "name"))
    tyres, battery, working_days = Counter(), Counter(), defaultdict(set)
    for wo, kind, service in new.select("work_order_items", "work_order_id", "item_type", "service_id"):
        month = opened_on[wo][:7]
        working_days[month].add(opened_on[wo])
        if kind == "labor":
            tyres[month] += category[service] == "tyres"
            battery[month] += name[service].startswith("Akü")
    def per_day(counter, month):
        return counter[month] / len(working_days[month])
    volume = Counter(d[:7] for d in opened_on.values())
    check(per_day(tyres, "2026-11") > 1.5 * per_day(tyres, "2026-10"), "winter tyres peak in November 2026",
          (per_day(tyres, "2026-10"), per_day(tyres, "2026-11")))
    if as_of >= "2027-01-01":
        check(per_day(tyres, "2026-11") > 1.5 * per_day(tyres, "2026-12"), "tyres fall in December 2026")
        check(per_day(battery, "2026-12") > 1.3 * per_day(battery, "2026-11"), "batteries rise in December 2026",
              (per_day(battery, "2026-11"), per_day(battery, "2026-12")))
        growth = sum(volume[f"2026-{m}"] for m in ("11", "12")) / sum(volume[f"2025-{m}"] for m in ("11", "12"))
        check(1.08 < growth < 1.22, "about 15 % more visits than a year before", growth)
        check(volume["2026-12"] > 3500, "December 2026 is a full month", volume["2026-12"])
    if as_of == "2027-01-31":
        check(per_day(battery, "2027-01") > 1.3 * per_day(battery, "2026-11"), "batteries stay high in January 2027")
    for table in ("customers", "vehicles", "reviews"):
        months = Counter(v[:7] for v in new.column(table, "created_at"))
        autumn = [months[m] for m in ("2026-08", "2026-09", "2026-10", "2026-11")]
        check(min(autumn) > 0.7 * max(autumn), f"{table}: no gap at the join", autumn)

    notes = (f"rows {sum(map(len, new.rows.values())):,}; changed default rows "
             + ", ".join(f"{t} {n}" for t, n in changed_rows.items() if n)
             + f"; as-of day {dict(today)}; weeks ahead {weeks}; open orders {len(open_orders)}; below reorder {below}")
    return check.failed, check.passed, notes


def run(default: Path, case: str) -> tuple[str, list[str], int, str, float]:
    started = time.monotonic()
    failed, passed, notes = check_default(default) if case == "default" else check_as_of(default, case)
    return case, failed, passed, notes, time.monotonic() - started


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--jobs", type=int, default=min(4, os.cpu_count() or 1))
    args = parser.parse_args()
    bad = 0
    with tempfile.TemporaryDirectory(prefix="autocare-seed-") as tmp, ProcessPoolExecutor(args.jobs) as pool:
        default, cases = Path(tmp) / "default", ("default", *AS_OF_DAYS)
        generate(default, None)
        for case, failed, passed, notes, seconds in pool.map(run, [default] * len(cases), cases):
            print(f"{'FAIL' if failed else 'ok  '} {case}: {passed} checks passed, {len(failed)} failed "
                  f"({seconds:.0f} s) - {notes}")
            for line in failed[:20]:
                print(f"       {line}")
            bad += len(failed)
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()

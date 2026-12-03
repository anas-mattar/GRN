"""Load test for the GRN gateway: several workers photographing cartons at the same time.

Each simulated worker repeats what the app does for one carton:
  1. POST /api/v1/scans    (upload the photo; the server reads the date; the phone waits up to 10 s for this)
  2. POST /api/v1/receipts (confirm the carton; the server validates and posts it to inventory)

Python 3.9+ standard library only. Run against the mock inventory API, never the real one: it creates GRN lines.

  python tools/loadtest.py --workers 4 --cartons 60

The gateway limits each device (IP address) to 60 photos per minute. All simulated workers share this PC's
address, so start the gateway with higher limits for the test (PowerShell):
  $env:Security__ScansPerMinute = 100000; $env:Security__RequestsPerMinute = 100000; dotnet run
"""

import argparse
import json
import os
import statistics
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid
from collections import Counter
from itertools import zip_longest

HERE = os.path.dirname(os.path.abspath(__file__))

# Sample photos (synthetic), what the phone's OCR would have read on each, and the right date for a
# supplier that prints day-first (DMY) or month-first (MDY): "12/05/2027" is 12 May or 5 December.
SAMPLES = [
    ("carton-oil.jpg", "MFG 01/12/2026\nEXP 12/05/2027", {"DMY": "2027-05-12", "MDY": "2027-12-05"}),
    ("carton-oil-sideways.jpg", "MFG 01/12/2026\nEXP 12/05/2027", {"DMY": "2027-05-12", "MDY": "2027-12-05"}),
    ("carton-dotmatrix.jpg", "EXP 25.06.27", {"DMY": "2027-06-25", "MDY": "2027-06-25"}),
]
PHONE_WAIT_SECONDS = 10  # the app's timeout for the server reading


def request(method, url, body=None, headers=None, timeout=120):
    req = urllib.request.Request(url, data=body, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read() or b"null")
        except ValueError:
            return e.code, None


def multipart(fields, file_field, file_name, file_bytes):
    boundary = uuid.uuid4().hex
    parts = []
    for name, value in fields.items():
        parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"\r\n\r\n{value}\r\n'.encode())
    parts.append(
        f'--{boundary}\r\nContent-Disposition: form-data; name="{file_field}"; filename="{file_name}"\r\n'
        f"Content-Type: image/jpeg\r\n\r\n".encode() + file_bytes + b"\r\n")
    parts.append(f"--{boundary}--\r\n".encode())
    return b"".join(parts), {"Content-Type": f"multipart/form-data; boundary={boundary}"}


def pct(values, p):
    if not values:
        return float("nan")
    values = sorted(values)
    return values[min(len(values) - 1, max(0, int(round(p / 100 * len(values))) - 1))]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--gateway", default="http://localhost:5090")
    ap.add_argument("--workers", type=int, default=4, help="workers photographing at the same time")
    ap.add_argument("--cartons", type=int, default=40, help="cartons in total")
    ap.add_argument("--think", type=float, default=0.0, help="seconds a worker spends between cartons")
    args = ap.parse_args()
    api = args.gateway.rstrip("/") + "/api/v1"

    status, boot = request("GET", f"{api}/sync/bootstrap")
    if status != 200:
        sys.exit(f"Cannot load purchase orders from {api}/sync/bootstrap (HTTP {status}). Is the gateway running?")
    # Spread cartons over open lines, never more than a line still needs; one sample photo per line so each
    # line's cartons share a date (as in a real shipment).
    per_line = [
        [(po, line, SAMPLES[i % len(SAMPLES)])] * line["remainingCartons"]
        for i, (po, line) in enumerate((po, line) for po in boot["purchaseOrders"] for line in po["lines"])
    ]
    # Round-robin over lines so workers hit different lines at the same time.
    slots = [s for group in zip_longest(*per_line) for s in group if s is not None]
    if not slots:
        sys.exit("No open purchase-order lines to receive against. Reset the mock: POST http://localhost:5080/_mock/reset")
    plan = slots[: args.cartons]
    if len(plan) < args.cartons:
        print(f"Only {len(plan)} cartons are still open on the mock's purchase orders; testing with those.")

    date_order = {s["id"]: s["dateOrder"] for s in boot["suppliers"]}
    images = {name: open(os.path.join(HERE, "loadtest-images", name), "rb").read() for name, _, _ in SAMPLES}
    scan_times, receipt_times, statuses, errors = [], [], Counter(), Counter()
    lock = threading.Lock()
    next_index = iter(range(len(plan)))

    def worker():
        while True:
            with lock:
                i = next(next_index, None)
            if i is None:
                return
            po, line, (image, device_text, expected_by_order) = plan[i]
            expected = expected_by_order.get(date_order.get(po["supplierId"], "DMY"), expected_by_order["DMY"])
            scan_id = str(uuid.uuid4())
            body, headers = multipart(
                {"scanId": scan_id, "supplierId": po["supplierId"], "itemId": line["itemId"], "deviceText": device_text},
                "image", image, images[image])
            t = time.perf_counter()
            status, scan = request("POST", f"{api}/scans", body, headers)
            elapsed = time.perf_counter() - t
            with lock:
                if status in (200, 201):
                    scan_times.append(elapsed)
                    if scan.get("expiryDate") != expected:
                        errors[f"read {scan.get('expiryDate')} instead of {expected}"] += 1
                else:
                    errors[f"scan HTTP {status} {(scan or {}).get('code', '')}"] += 1
                    continue

            confirmed = scan.get("expiryDate") or expected
            receipt = json.dumps({
                "operationId": str(uuid.uuid4()), "scanId": scan_id, "purchaseOrderId": po["id"],
                "lineId": line["lineId"], "cartons": 1, "confirmedExpiryDate": confirmed,
                "confirmedSource": "Server", "receivedBy": "loadtest",
            }).encode()
            t = time.perf_counter()
            status, result = request("POST", f"{api}/receipts", receipt, {"Content-Type": "application/json"})
            elapsed = time.perf_counter() - t
            with lock:
                if status in (200, 201):
                    receipt_times.append(elapsed)
                    statuses[result["status"]] += 1
                else:
                    errors[f"receipt HTTP {status} {(result or {}).get('code', '')}"] += 1
            if args.think:
                time.sleep(args.think)

    print(f"{args.workers} worker(s), {len(plan)} cartons, gateway {args.gateway}")
    started = time.perf_counter()
    threads = [threading.Thread(target=worker) for _ in range(args.workers)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    total = time.perf_counter() - started

    done = sum(statuses.values())
    within = sum(1 for s in scan_times if s <= PHONE_WAIT_SECONDS)
    print()
    print(f"Throughput:            {done / total * 60:.0f} cartons/minute ({done} in {total:.0f} s)")
    if scan_times:
        print(f"Photo read (scan):     median {statistics.median(scan_times):.1f} s, 95% under {pct(scan_times, 95):.1f} s, slowest {max(scan_times):.1f} s")
        print(f"Answered within {PHONE_WAIT_SECONDS} s: {within}/{len(scan_times)} ({within / len(scan_times):.0%}); "
              f"the rest would fall back to the phone's own reading")
    if receipt_times:
        print(f"Confirm (receipt):     median {statistics.median(receipt_times):.2f} s, 95% under {pct(receipt_times, 95):.2f} s")
    print(f"Receipt statuses:      {dict(statuses)}")
    if errors:
        print(f"Problems:              {dict(errors)}")


if __name__ == "__main__":
    main()

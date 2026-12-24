# GRN Receiving — project handover (for Claude)

You are taking over a working project. Read this first, then the code. Repo: https://github.com/anas-mattar/GRN (also on the owner's Windows PC at `D:\solutions\GNR`). Full technical guide (Claude Doc): https://claude.ai/artifact/JrHLnVUNauYRWhXjupR6tS · non-technical overview: https://claude.ai/artifact/DnguoqqpfECqxcqP1LAAWG

## Business problem
Warehouse inbound. Suppliers send cartons with no expiry date recorded and no ASN. A worker photographs each carton with a phone; the system reads the printed expiry date from the photo, creates a GRN line and increases stock in the company's in-house inventory system.

## Hard requirements (agreed with the owner)
- One photo = one carton. No quantity entry. Photographed carton by carton, manually (conveyor later).
- The date is ALWAYS read automatically, online or offline. Workers never type a date.
- Android and iOS. UI in English only.
- Servers in .NET.
- Inventory read API exists; the GRN write API is not built yet → a .NET mock stands in.
- Photos stay on the company network. They go to Anthropic only if `ANTHROPIC_API_KEY` is set (off by default).
- WiFi is mostly good; throughput is unknown.

## Architecture
Phone app → Cloudflare Tunnel (HTTPS) → Gateway (.NET) → { OCR service (Python, local), Inventory API (mock), SQLite + photos }. Everything server-side runs in Docker Desktop on the owner's Windows PC. Only the gateway is exposed (127.0.0.1:5090 + tunnel).

| Part | Path | Tech |
| --- | --- | --- |
| Mobile app | `mobile/grn_receiving` | Flutter 3.50.1, Material 3 (`material_ui`), google_mlkit_text_recognition 1.0.3, image_picker (1600 px, q85), sqflite |
| Gateway | `src/Grn.Gateway` | .NET 10 minimal APIs, EF Core SQLite (WAL), background worker |
| OCR service | `ocr-service` | Python 3.12, PaddleOCR 3.8 / PaddlePaddle 3.3.1, FastAPI, port 5100 |
| Inventory mock | `src/Grn.MockApi` | .NET 10, in-memory, seed data SUP-001/002/003 |
| Tests | `tests/Grn.Gateway.Tests`, `mobile/grn_receiving/test` | xUnit (94), flutter_test (63+) |
| Deploy | `docker-compose.yml`, `.env.example`, `deploy.ps1`, `deploy.sh`, `deploy/` | Docker Compose, cloudflared 2026.12.0 |
| CI | `.github/workflows/{tests,docker,build-apps}.yml` | GitHub Actions |
| API contracts | `contract/openapi.json` (inventory), `contract/gateway-openapi.json` | OpenAPI |

## Flow
1. App downloads offline package `GET /api/v1/sync/bootstrap` (open POs, items with shelf life, supplier date order DMY/MDY/YMD).
2. Worker picks PO + line, photographs one carton (`scanId` UUID). ML Kit reads text on the phone (<0.1 s); Dart parser finds the date and shows it at once.
3. In the background the app uploads the photo to `POST /api/v1/scans` (with the phone's text) and waits up to 60 s for the server reading. The worker does not wait. Card shows "Phone x s · Server y s"; server date wins when present; disagreements/low confidence are highlighted.
4. Worker confirms → local receipt (1 carton, `operationId`, confirmed date + source, lot, worker name). Camera reopens; lot is kept.
5. Outbox sync (every 30 s, 5 min full, on network change/resume, single-flight): stages `scanPending` → `receiptPending` → `submitted`; status polled in batches of 200. Phone photos deleted 7 days after upload.
6. Gateway `POST /api/v1/receipts` → `ReceiptValidator` → `Queued` → posts `POST /grn-lines` to inventory → `Posted`; or `PendingReview` for a supervisor (approve/reject). Inventory down → retry with back-off (10 s → 5 min).
Statuses: Received, PendingReview, Queued, Posted, Rejected.

## Date reading
- Readers (`Extraction/`, `Extraction:Provider=Auto`): Anthropic if API key, else PaddleOCR if `PaddleOcr:BaseUrl`, else DeviceText (phone's text). PaddleOcrReader falls back to the phone's text on failure.
- `ExpiryParser` exists twice with IDENTICAL rules: `src/Grn.Gateway/Extraction/ExpiryParser.cs` and `mobile/grn_receiving/lib/expiry/expiry_parser.dart`. Any rule change must be made in both and covered by tests on both sides (same text cases in `ExpiryParserTests.cs` and `expiry_parser_test.dart`).
- Parser handles: DMY/MDY/YMD, compact 6/8-digit dates, English+Malay month names, printed hints like `(DD/MM/YYYY)`, keywords in English/Malay/Arabic (EXP, BEST BEFORE, USE BY, GUNA SEBELUM, TARIKH LUPUT, MFG, PRODUCTION DATE, …), column-heading label mapping (n-th label → n-th date, skipping LOT lines), label after the date, label sanity swap, run-together dates, slash read as 1/7 between compact dates, O→0 / I,L,|→1 inside numbers, expiry derived from manufacture date + shelf life.
- Confidence: 0.95 labeled; 0.8 derived from labeled MFG; 0.65 single unlabeled; etc. Min auto-accept 0.70.
- Issue codes: READING_MISMATCH, NO_EXPIRY_DATE, LOW_CONFIDENCE, AMBIGUOUS_DATE_ORDER, EXPIRED, BEYOND_SHELF_LIFE, SHORT_SHELF_LIFE (off), BATCH_MISMATCH (vs Posted/Queued only), INVENTORY_REJECTED, INVENTORY_ERROR (review); DERIVED_FROM_MANUFACTURE, SERVER_CHECK_UNAVAILABLE (info).
- OCR service (`ocr-service/app.py`): PP-OCRv6 medium (mobile misreads dot-matrix), det 960 px, `enable_mkldnn=False` (oneDNN breaks), worker pool 1 per 4 cores. Second straightened pass only if no date AND mean confidence < 0.85. Splits a tall merged box (≥1.5× median height, ≥4 digits, no date) into two halves with side padding — fixes M&M's two dot-matrix lines. ~5–13 s per photo on the owner's PC.

## Security
Device + supervisor keys in `X-Api-Key` (≥24 chars, SHA-256 hashed, constant-time compare; 401/403). Rate limits per IP via `CF-Connecting-IP` (300 req/min, 60 scans/min). 8 MB cap, file type sniffed from bytes. CORS closed, OpenAPI off in Docker. Containers non-root. Idempotent on `scanId` / `operationId` with per-ID locks. `.env` is git-ignored — never commit it or keys.

## Running it
Windows PowerShell in `D:\solutions\GNR`: `.\deploy.ps1 -Quick` (temporary trycloudflare URL, changes on every restart), `-Token <token>` (permanent named tunnel), `-Local` (localhost:5090), `-NoBuild`. The script creates `.env` with keys and prints the URL + device key for the phones. Useful: `docker compose ps`, `docker compose logs -f gateway`, `docker compose --profile quick-tunnel logs cloudflared-quick`, `docker compose cp gateway:/app/data/images .\photos`. Gateway root `/` returns `{"service":"GRN Gateway",...}`; there is no Swagger UI.

## Builds
GitHub Actions "Build test apps" (on demand): Android APK and unsigned iOS .ipa (ML Kit bundle added by `ios/add_mlkit_bundle.rb`; newest Xcode selected; input `mac` = `macos-latest` or `macos-15-intel` when Apple-silicon runners are busy). Artifacts kept 14 days. iPhone install: Sideloadly + free Apple ID (7 days), then Settings → General → VPN & Device Management → Trust, and Developer Mode on. Trigger via REST (`gh api -X POST repos/anas-mattar/GRN/actions/workflows/build-apps.yml/dispatches -f ref=main -F 'inputs[android]=false' -F 'inputs[ios]=true' -f 'inputs[mac]=macos-15-intel'`).

## Current state (24 Dec 2026)
- Works end to end with the mock inventory. All tests pass.
- Real cartons verified on the server path: Snickers (BEST BEFORE / PRODUCTION DATE headings), import sticker `071127` + GUNA SEBELUM, M&M's dot-matrix (4 Aug 2027 / 5 Aug 2026).
- Phone ML Kit cannot read dot-matrix print (M&M's) — it garbles and merges the lines; only the server gets it. Many test photos so far were photos of a monitor (moiré), which makes it worse.
- Recent incident: quick-tunnel URL went stale after a Docker restart; fix = `docker compose --profile quick-tunnel up -d --force-recreate cloudflared-quick` and update the app's Server URL. Recommend a named tunnel.

## Open decisions / next steps
1. Guide-box camera (frame the date line, OCR the enlarged crop, keep full photo as evidence) — proposed, awaiting owner's go-ahead; main fix for dotted print on the phone.
2. Real inventory GRN write API per `contract/openapi.json`; then set `INVENTORY_URL`.
3. Sign-in method (personal accounts / AD / Microsoft 365) — undecided; today one shared device key.
4. GRN grouping: per carton (current) vs per PO line + expiry date — undecided.
5. Optional cloud fallback sending only the date crop — undecided.
6. Supervisor review screen (today: API only, `Grn.Gateway.http`).
7. Load test on the production PC (`tools/loadtest.py`), size `GRN_OCR_WORKERS`.
8. Named Cloudflare tunnel, scheduled backups of the `gateway-data` volume, EF Core migrations, store distribution (Play internal testing / TestFlight).

## Working conventions
- Owner works on Windows; scripts must stay PowerShell 5.1 compatible (`*.ps1` CRLF, `*.sh` LF via `.gitattributes`).
- Keep C# and Dart parsers in lockstep; add every real misread as a test case on both sides.
- Never send photos off-network by default; never add manual date entry.
- The owner writes Arabic and English; DEPLOY.md and README.md are in Arabic, the app UI is English.

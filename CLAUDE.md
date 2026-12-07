# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

Alarmy is a smart light alarm system with three independently-versioned components in one repo:

- `backend/` — FastAPI service (Python, uv) storing alarms in SQLite and pushing schedules/commands to the Pico.
- `frontend/` — React 19 + Vite + Tailwind + shadcn/radix UI for managing alarms. Built and served as static files by the backend (`FRONTEND_DIST` in `backend/app/config.py`), not run standalone in prod.
- `embedded/` — Rust firmware (Embassy async runtime) for a Raspberry Pi Pico W that drives an LED strip and buzzer, workspace with `bootloader` + `firmware` crates.

The whole stack is built via the root multi-stage `Dockerfile` (frontend build → backend deps → firmware build → single production image) and deployed as one container.

## Common Commands

### Backend (`backend/`)
```bash
uv sync --group dev            # install deps
uv run uvicorn app.main:app --reload   # run dev server
uv run pytest                  # run all tests
uv run pytest tests/test_alarm_api.py -k some_test  # run a single test
uv run ruff check               # lint
uv run ty check                 # type check
```
Migrations use Alembic (`backend/alembic.ini`, `backend/migrations/`); `init_db()` in `app/database/setup.py` runs `alembic upgrade head` automatically on startup — new schema changes need a generated migration, not just model edits.

### Frontend (`frontend/`)
```bash
bun install --frozen-lockfile
bun run dev            # vite dev server, /api served by the in-memory mock in mockBackend.ts
BACKEND_URL=http://localhost:8000 bun run dev   # proxy /api to a real backend instead
bun run build           # production build
bun run check           # tsc --noEmit
bun run lint             # eslint
bun run test             # vitest run
bun audit                # dependency vulnerability scan
```

### Embedded (`embedded/firmware/`, `embedded/bootloader/`)
WiFi credentials are not compiled in: like the CYW43 blobs they are preflashed per device at a fixed address (`WIFI_CREDS`, the 4 KB sector after the CYW43 blobs) with `uv run scripts/flash_blobs.py` (picotool), so the public OTA `firmware.bin` holds no secrets.
```bash
cargo check     # from embedded/, checks whole workspace
cargo clippy
cargo build --release --bin firmware
```
Target is `thumbv6m-none-eabi` (RP2040). See `embedded/README.md` for flashing and `embedded/memory_layout.toml` for the flash partition layout, from which both crates' `build.rs` generate `memory.x` (bootloader / CYW43 firmware blobs / active app / DFU slot — this matters for the OTA update mechanism in `firmware/src/ota/`).

### PCB (`embedded/pcb/`)
KiCad 10 carrier board for a socketed Pico W, **maintained by hand in KiCad** (`embedded/pcb/alarmy/`, custom symbols/footprints in `embedded/pcb/lib/`, JLC fab outputs in `alarmy/production/`).

The firmware's pin map in `firmware/src/main.rs` follows the board's U1 pad nets — the schematic is the source of truth, so a GPIO change on the board means changing `main.rs` to match:

| Net | GPIO | Firmware use |
|---|---|---|
| `BTN1` / `BTN2` / `BTN3` | GP14 / GP12 / GP7 | cancel / fetch / display toggle (switch to 3V3, LED + 330R as pull-down) |
| `BUZZER` | GP15 | PWM slice 7 channel B |
| `HEARTBEAT` / `UPDATE` / `ERROR` | GP2 / GP3 / GP4 | heartbeat / OTA download / panic LEDs |
| `WS_DATA_3V3` | GP16 | LED strip data (PIO1), buffered to 5 V by a 74AHCT1G125 |
| `I2C_SDA` / `I2C_SCL` | GP26 / GP27 | I2C1, SSD1315 OLED |

### Full stack
```bash
docker compose up -d --build
```

## Architecture Notes

**Backend ↔ Pico communication is two-way and asymmetric:**
- Backend → Pico: raw TCP, plaintext command strings (`app/communication/tcp_client.py`, `PICO_HOST`/`PICO_PORT` in `config.py`), e.g. sent on startup (`CheckUpdate`) to trigger firmware update checks.
- Pico → Backend: HTTP, the Pico polls the backend's `time_api`/`alarm_api`/`firmware_api` routes for schedules, time sync, and OTA firmware binaries (`embedded/firmware/src/net/http_client.rs`).

**Backend layering**: `routes/` (FastAPI routers) → Pydantic models in `models/` → SQLAlchemy models in `database/models.py`, with `to_model()`/`from_model()` conversion methods bridging the two. `database/interaction.py` holds the actual CRUD used by routes. `app/main.py` wires routers, serves the built frontend as static files, and has a catch-all SPA route (must stay last) for client-side routing.

**Firmware is dual-core**: `main.rs` spawns two Embassy executors — core0 runs networking (`net::spawn`, which also starts the `wifi` actor, which rejoins when the link drops or the backend stays unreachable), time sync (`time_lib`), the alarm scheduler (`alarm`), and OTA (`OtaActor`); core1 runs hardware I/O: the `HardwareActor` (owns `LedDriver` and `BuzzerDriver`, self-tests them at boot, then plays whatever state is requested through `HardwareHandle` until it finishes or another request replaces it — a request for the state already playing is ignored), the display (initialises itself, retrying on failure), buttons and the heartbeat. Actors own their mailbox (a private `Mailbox<XMsg>` static from `mailbox.rs`: a bounded channel of the actor's message enum, posted to without blocking, with `post_or_warn` for messages that may be dropped when full) and others reach it through a `Copy` handle from `module::handle()` (`HardwareHandle`, `AlarmHandle`, `OtaHandle`, `DisplayHandle`, `InputHandle`), which works across cores. Messages are for commands; read-mostly state an actor owns is published on a private `Watch` static instead, which others get a receiver for from `module::subscribe()` (`hardware` → `HardwareState`, `time_lib` → `TimeSync`, `alarm` → `AlarmStatus`, `net::wifi` → connected); each watch's `SUBSCRIBERS` constant must be raised when adding a subscriber. Failures are reported to `health` (`health::report(Fault::X, cause)` / `health::clear`), which logs each fault once when it starts and when it recovers and publishes the active `Faults` for the display; retry loops use `health::Backoff` (`RETRY_DELAY_S` doubling up to the `max_doublings` it is created with, `Backoff::default()` capping at `MAX_BACKOFF_DOUBLINGS` in `config/api_config.rs`). The display only subscribes, so it needs nothing from core0's actors (which hold the network stack and can't cross cores). Buttons and the TCP server only report inputs to the `input` actor, which decides what they mean (the TCP server answers `Version` itself); `CORE1_START` holds core1 back until logging is up. An actor's task function only calls its `run` method; one-shot tasks with no actor behind them (`crash_report_task`, `stability_task` in `supervisor/crash.rs`) keep their body. Logging (`logging/`) fans out to both USB serial and HTTP (to the backend's `logging_api`) via `MultiLogger`, started with `logging::spawn`, with the HTTP uploader started by `logging::spawn_http_log` once the network is up. Each module with tasks exposes a `spawn(spawner, …)` entry point, placed at the bottom of the file just above the task function, and task functions are named `<name>_task`. File names follow the role: `driver.rs` only for code that drives a peripheral (`led`, `buzzer`, `button`, `display`), `actor.rs` for a module's main actor (its struct, message enum, handle and task), otherwise a descriptive name (`alarm/scheduler.rs`, `time_lib/clock.rs`, `logging/http_log.rs`, `net/wifi.rs`).

**OTA/versioning**: firmware version comes from `embedded/firmware/Cargo.toml` (`CARGO_PKG_VERSION_*`), and the Dockerfile extracts it into `firmware/version.txt` alongside the compiled `firmware.bin`, both served by the backend's `firmware_api` for the Pico to check/download updates against. Images are Ed25519-signed (SHA-512 digest, embassy-boot's `verify_and_mark_updated`): the Docker build signs `firmware.bin` into `firmware.sig` with the `FIRMWARE_SIGNING_KEY` build secret via `embedded/scripts/signing_key.py`, `/api/firmware/signature` serves it, and the firmware rejects any update that doesn't verify against `embedded/firmware/signing_key.pub` (compiled in). Changing the key pair needs an update signed with the old key, or a USB flash.

## CI (`.github/workflows/`)

- `pr-checks.yml`: runs backend (`ty check`, `ruff check`, `pytest`), frontend (`tsc`, `eslint`, `vitest`), and embedded (`cargo check`, `cargo clippy`) independently — mirror these when validating changes locally.
- `deploy.yml`: on push to `main`, builds+pushes the arm64 Docker image to GHCR, then SSHes over Tailscale to the staging host, which runs `scripts/restart.sh`. The SSH key in the `STAGING_SSH_KEY` secret is pinned on the host to a forced command (`command="/opt/alarmy/scripts/restart.sh",restrict,from=<Tailscale ranges>` in the `deploy` user's `authorized_keys`), so the workflow just runs `ssh -T staging` and the key can run nothing else; each app has its own key. `restart.sh` runs `stop.sh` (`docker compose down`) then `deploy.sh` (`git pull` + `docker compose pull` + `up -d` + health check); the scripts resolve paths from their own location and `cd` to the repo root, so they work from any working directory.

## Backups

The `alarmy-backup` service in `docker-compose.yml` (`offen/docker-volume-backup:v2`) archives the `alarmy_data` volume (`alarms.db`) nightly at 03:00 to `${BACKUP_ARCHIVE_ROOT}/alarmy` on the host, keeping 30 days of `.tar.gz` files (older ones pruned automatically). `BACKUP_ARCHIVE_ROOT` must be set on the host (same mechanism as `${DNS_IP}`) to the mount point of the external backup HDD, e.g. `/mnt/backup-hdd`. During each backup the `alarmy` container is briefly stopped and restarted (via the `docker-volume-backup.stop-during-backup` label) to guarantee a consistent copy of the SQLite file.

To restore: `docker compose stop alarmy`, extract the desired `alarmy-<timestamp>.tar.gz` from the archive directory so `alarms.db` lands back at the `alarmy_data` volume's `/app/data` path, then `docker compose start alarmy`.

## Supply chain

Dependencies are locked and installed only from lockfiles (`bun install --frozen-lockfile`, `uv sync --locked`/`--frozen`, `cargo --locked`), and new releases are ignored for 10 days (`minimumReleaseAge` in `frontend/bunfig.toml`, `exclude-newer` in `backend/pyproject.toml` and the `signing_key.py` script metadata). `signing_key.py` has its own lock (`signing_key.py.lock`, refresh with `uv lock --script scripts/signing_key.py` from `embedded/`); the Docker signer stage installs from it before the key is mounted and signs offline.

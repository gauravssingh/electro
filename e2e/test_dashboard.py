"""Browser end-to-end tests against an isolated local Electro instance."""

from datetime import datetime, timedelta, timezone
from threading import Thread
from types import SimpleNamespace

import pytest
from werkzeug.serving import make_server

playwright_api = pytest.importorskip(
    "playwright.sync_api",
    reason="Install requirements-e2e.txt to run browser E2E tests",
)
expect = playwright_api.expect
sync_playwright = playwright_api.sync_playwright

from app import create_app
from storage.repository import SnapshotRepository


pytestmark = pytest.mark.e2e


def _utc_string(value: datetime) -> str:
    return value.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class FakePoller:
    """Local poller stub that never contacts the ELNet service."""

    def __init__(self, repository: SnapshotRepository):
        self.repository = repository
        self.client = SimpleNamespace(meter_id=1042)
        self.status = "connected"
        self.stale = False
        self.last_error_category = None
        self.last_error_message = None
        self.is_collector_owner = True
        self.collector_running = False
        self.is_fetching = False
        self.last_success_at_utc = _utc_string(datetime.now(timezone.utc))

    def get_status_info(self):
        return {
            "status": self.status,
            "stale": self.stale,
            "last_attempt_at": self.last_success_at_utc,
            "last_success_at": self.last_success_at_utc,
            "last_error_category": self.last_error_category,
            "last_error_message": self.last_error_message,
            "consecutive_failures": 0,
            "polling_enabled": True,
            "is_fetching": self.is_fetching,
            "is_collector_owner": self.is_collector_owner,
            "collector_running": self.collector_running,
            "poll_interval_seconds": 15,
        }

    def fetch_once(self, manual=False):
        self.last_success_at_utc = _utc_string(datetime.now(timezone.utc))
        snapshot = {
            "observed_at_utc": self.last_success_at_utc,
            "meter_id": self.client.meter_id,
            "meter_balance": 1650.0,
            "relay_status": "ON",
            "kwh_rec_today": 8.0,
            "kwh_rec_month": 120.0,
            "eb_dg_status": 0,
        }
        self.repository.insert_snapshot(snapshot)
        return True, snapshot, None


@pytest.fixture(scope="session")
def chromium():
    with sync_playwright() as playwright:
        browser = playwright.chromium.launch(headless=True)
        yield browser
        browser.close()


@pytest.fixture
def electro_server(tmp_path):
    database = tmp_path / "electro-e2e.db"
    repository = SnapshotRepository(str(database), poll_interval_seconds=15)
    repository.init_db()
    poller = FakePoller(repository)

    app = create_app(
        test_config={
            "TESTING": True,
            "ELECTRO_DB_PATH": str(database),
            "ELECTRO_API_TOKEN": None,
            "ELECTRO_NOTIFICATIONS_ENABLED": False,
            "ELNET_POLL_INTERVAL_SECONDS": 15,
            "POLLING_SERVICE": poller,
        },
        start_poller=False,
    )

    now = datetime.now(timezone.utc).replace(microsecond=0)
    start = now - timedelta(hours=167)
    samples = [
        (start, 2000.0),
        (start + timedelta(hours=8), 1900.0),
        (start + timedelta(hours=8, seconds=15), 0.0),
        (start + timedelta(hours=8, seconds=30), 1900.0),
        (now - timedelta(hours=12), 1800.0),
        (now, 1700.0),
    ]
    for observed_at, balance in samples:
        repository.insert_snapshot({
            "observed_at_utc": _utc_string(observed_at),
            "meter_id": 1042,
            "meter_balance": balance,
            "relay_status": "ON",
            "kwh_rec_today": 8.0,
            "kwh_rec_month": 120.0,
            "eb_dg_status": 0,
        })

    server = make_server("127.0.0.1", 0, app, threaded=True)
    thread = Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield SimpleNamespace(
            url=f"http://127.0.0.1:{server.server_port}",
            poller=poller,
        )
    finally:
        server.shutdown()
        thread.join(timeout=5)
        server.server_close()


@pytest.fixture
def dashboard(chromium, electro_server):
    context = chromium.new_context(viewport={"width": 1280, "height": 900})
    page = context.new_page()
    # These vendor assets are not part of Electro's behavior under test.
    page.route("https://**/*", lambda route: route.abort())
    page.goto(electro_server.url, wait_until="domcontentloaded")
    yield page
    context.close()


def test_dashboard_loads_latest_meter_snapshot(dashboard):
    expect(dashboard.locator("#metric-balance")).to_have_text("1700.00")
    expect(dashboard.locator("#connection-text")).to_contain_text("Live")


def test_analytics_range_recalculates_forecast_and_ignores_single_zero(dashboard):
    expect(dashboard.locator("#analytics-burn-hourly")).to_have_text("₹8.33")

    dashboard.locator("#tab-analytics").click()
    with dashboard.expect_response(
        lambda response: "/api/history?range=7d" in response.url
    ):
        dashboard.locator('[data-range="7d"]').click()

    expect(dashboard.locator("#forecast-range-badge")).to_have_text("7D")
    expect(dashboard.locator("#analytics-burn-hourly")).to_have_text("₹1.80")
    expect(dashboard.locator("#analytics-burn-daily")).to_have_text("₹43.10")


def test_manual_refresh_updates_balance_from_local_poller(dashboard):
    expect(dashboard.locator("#metric-balance")).to_have_text("1700.00")

    with dashboard.expect_response(
        lambda response: response.url.endswith("/api/refresh")
        and response.request.method == "POST"
    ):
        dashboard.get_by_role("button", name="Refresh telemetry reading").click()

    expect(dashboard.locator("#metric-balance")).to_have_text("1650.00")


def test_dashboard_surfaces_stale_telemetry(dashboard, electro_server):
    electro_server.poller.status = "stale"
    electro_server.poller.stale = True
    electro_server.poller.last_error_category = "network_error"
    electro_server.poller.last_error_message = "Connection timed out"

    dashboard.reload(wait_until="domcontentloaded")

    expect(dashboard.locator("#connection-text")).to_contain_text("Stale Data")
    expect(dashboard.locator("#alert-title")).to_have_text("Connection Degraded (Stale Data)")

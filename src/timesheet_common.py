"""Side-effect-free constants and state helpers shared by SilentSheet workflows."""

from __future__ import annotations

import base64
from datetime import date
import hashlib
import json
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen

PORTAL_URL = "https://www.ultimatix.net/uxportal/uxportalhome.html/Megamenu"
TIMESHEET_URL = "https://timesheet.ultimatix.net/timesheetEntry/"
WAIT_TIMEOUT = 30
NETWORK_TIMEOUT = 600
NAVIGATION_RETRIES = 5
TIMESHEET_LOAD_RETRIES = 5

DEFAULT_TASK_NAME = "Development"
DEFAULT_CHARGE_TYPE = "Billable"
DEFAULT_EFFORT = "9"

GITHUB_REPO = "zpratikpathak/SilentSheet-Ultimatix"
GITHUB_BRANCH = "home"
GITHUB_GIT_API_URL = f"https://api.github.com/repos/{GITHUB_REPO}/git"
GH_PROXY_PREFIX = "https://gh-proxy.org/"
GITHUB_API_HEADERS = {
    "User-Agent": "SilentSheet",
    "Accept": "application/vnd.github+json",
}

CHARGE_TYPE_COLUMNS = {
    "Billable": 2,
    "Non Billable": 3,
    "Over Time": 4,
    "Weekend Overtime": 5,
    "Morning Shift": 6,
    "Night Shift": 7,
    "Evening Shift": 8,
    "On Call": 9,
}


def compute_git_blob_sha1(data: bytes) -> str:
    """Compute the Git blob SHA-1 hex digest for *data*."""
    digest = hashlib.sha1()
    digest.update(f"blob {len(data)}\0".encode("ascii"))
    digest.update(data)
    return digest.hexdigest()


def fetch_github_blob_file(
    file_path: str,
    *,
    git_api_url: str = GITHUB_GIT_API_URL,
    branch: str = GITHUB_BRANCH,
    proxy_prefix: str = GH_PROXY_PREFIX,
    timeout: int = 10,
    opener=urlopen,
) -> bytes:
    """Fetch a repository file via the GitHub Git Trees + Blobs API.

    Falls back to ``gh-proxy.org`` when GitHub returns HTTP 403/429 or reports
    zero remaining rate-limit quota.
    """
    normalized_path = file_path.strip("/")
    base_url = git_api_url.rstrip("/")
    use_proxy = False

    def get_json(endpoint: str) -> dict:
        nonlocal use_proxy
        direct_url = f"{base_url}/{endpoint}"
        proxy_url = f"{proxy_prefix}{direct_url}"

        if not use_proxy:
            try:
                req = Request(direct_url, headers=GITHUB_API_HEADERS)
                with opener(req, timeout=timeout) as resp:
                    headers = getattr(resp, "headers", None)
                    if headers is not None and headers.get("X-RateLimit-Remaining") == "0":
                        use_proxy = True
                    return json.loads(resp.read().decode("utf-8"))
            except HTTPError as exc:
                if exc.code not in (403, 429):
                    raise
                use_proxy = True

        req = Request(proxy_url, headers=GITHUB_API_HEADERS)
        with opener(req, timeout=timeout) as resp:
            return json.loads(resp.read().decode("utf-8"))

    tree_endpoint = (
        f"trees/{branch}?recursive=1" if "/" in normalized_path else f"trees/{branch}"
    )
    tree_payload = get_json(tree_endpoint)
    blob_sha = None
    for entry in tree_payload.get("tree", ()):
        if entry.get("type") == "blob" and entry.get("path") == normalized_path:
            blob_sha = entry.get("sha")
            break
    if not blob_sha:
        raise FileNotFoundError(
            f"Blob '{normalized_path}' not found in GitHub tree '{branch}'."
        )

    blob_payload = get_json(f"blobs/{blob_sha}")
    if blob_payload.get("encoding") != "base64" or "content" not in blob_payload:
        raise ValueError(
            f"Unexpected blob encoding for '{normalized_path}': {blob_payload.get('encoding')!r}"
        )

    raw_bytes = base64.b64decode(blob_payload["content"])
    actual_sha = compute_git_blob_sha1(raw_bytes)
    if actual_sha != blob_sha.lower():
        raise ValueError(
            f"Blob SHA mismatch for '{normalized_path}': expected {blob_sha}, got {actual_sha}"
        )
    return raw_bytes


def read_daily_state(path: Path) -> dict[str, str]:
    """Read daily state, treating missing, invalid, or unreadable files as empty."""
    try:
        state = json.loads(path.read_text(encoding="utf-8"))
    except (FileNotFoundError, json.JSONDecodeError, OSError):
        return {}
    return state if isinstance(state, dict) else {}


def is_marked(path: Path, key: str, today: date | None = None) -> bool:
    """Return whether *key* is marked with the supplied date (today by default)."""
    current_date = today or date.today()
    return read_daily_state(path).get(key) == str(current_date)


def mark(path: Path, key: str, today: date | None = None) -> None:
    """Set *key* to the supplied date while preserving other state values."""
    current_date = today or date.today()
    state = read_daily_state(path)
    state[key] = str(current_date)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(state), encoding="utf-8")

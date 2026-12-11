import base64
from datetime import date
from email.message import Message
import io
import json
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory
import sys
import unittest
from urllib.error import HTTPError

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from timesheet_common import (
    CHARGE_TYPE_COLUMNS,
    compute_git_blob_sha1,
    fetch_github_blob_file,
    is_marked,
    mark,
    read_daily_state,
)

REPO_ROOT = Path(__file__).resolve().parents[1]


class _FakeHttpResponse:
    def __init__(self, payload: dict, remaining: str = "59"):
        self._raw = json.dumps(payload).encode("utf-8")
        self.headers = {"X-RateLimit-Remaining": remaining}

    def read(self) -> bytes:
        return self._raw

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        return False


class DailyStateTests(unittest.TestCase):
    def test_state_is_keyed_by_date_and_preserves_other_keys(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "state.json"
            mark(path, "last_filled", date(2026, 9, 21))
            mark(path, "last_notified", date(2026, 9, 22))
            self.assertTrue(is_marked(path, "last_filled", date(2026, 9, 21)))
            self.assertFalse(is_marked(path, "last_filled", date(2026, 9, 22)))
            self.assertEqual(read_daily_state(path)["last_notified"], "2026-09-22")

    def test_invalid_state_is_empty(self):
        with TemporaryDirectory() as directory:
            path = Path(directory) / "state.json"
            path.write_text("not json", encoding="utf-8")
            self.assertEqual(read_daily_state(path), {})

    def test_charge_columns_preserve_existing_layout(self):
        self.assertEqual(CHARGE_TYPE_COLUMNS["Billable"], 2)
        self.assertEqual(CHARGE_TYPE_COLUMNS["On Call"], 9)


class GitHubBlobTests(unittest.TestCase):
    def test_fetches_blob_directly_and_verifies_sha(self):
        content = b'[project]\nversion = "4.3.0"\n'
        sha = compute_git_blob_sha1(content)
        urls = []

        def fake_opener(req, timeout=10):
            urls.append(req.full_url)
            if req.full_url.endswith("/trees/home"):
                return _FakeHttpResponse(
                    {"tree": [{"path": "pyproject.toml", "type": "blob", "sha": sha}]}
                )
            if req.full_url.endswith(f"/blobs/{sha}"):
                return _FakeHttpResponse(
                    {
                        "sha": sha,
                        "encoding": "base64",
                        "content": base64.b64encode(content).decode("ascii") + "\n",
                    }
                )
            raise AssertionError(f"Unexpected URL: {req.full_url}")

        fetched = fetch_github_blob_file("pyproject.toml", opener=fake_opener)
        self.assertEqual(fetched, content)
        self.assertTrue(
            all(url.startswith("https://api.github.com/") for url in urls), urls
        )

    def test_falls_back_to_gh_proxy_on_rate_limit(self):
        content = b'print("ok")\n'
        sha = compute_git_blob_sha1(content)
        urls = []

        def fake_opener(req, timeout=10):
            urls.append(req.full_url)
            if req.full_url.startswith("https://api.github.com/"):
                raise HTTPError(
                    req.full_url, 403, "rate limit exceeded", Message(), io.BytesIO(b"")
                )
            if req.full_url.endswith("/trees/home?recursive=1"):
                return _FakeHttpResponse(
                    {"tree": [{"path": "src/app.py", "type": "blob", "sha": sha}]}
                )
            if req.full_url.endswith(f"/blobs/{sha}"):
                return _FakeHttpResponse(
                    {
                        "sha": sha,
                        "encoding": "base64",
                        "content": base64.b64encode(content).decode("ascii"),
                    }
                )
            raise AssertionError(f"Unexpected URL: {req.full_url}")

        fetched = fetch_github_blob_file("src/app.py", opener=fake_opener)
        self.assertEqual(fetched, content)
        self.assertEqual(
            urls,
            [
                "https://api.github.com/repos/zpratikpathak/SilentSheet-Ultimatix/git/trees/home?recursive=1",
                "https://gh-proxy.org/https://api.github.com/repos/zpratikpathak/SilentSheet-Ultimatix/git/trees/home?recursive=1",
                f"https://gh-proxy.org/https://api.github.com/repos/zpratikpathak/SilentSheet-Ultimatix/git/blobs/{sha}",
            ],
        )

    def test_rejects_corrupted_blob_content(self):
        expected = compute_git_blob_sha1(b"expected")

        def fake_opener(req, timeout=10):
            if req.full_url.endswith("/trees/home"):
                return _FakeHttpResponse(
                    {"tree": [{"path": "pyproject.toml", "type": "blob", "sha": expected}]}
                )
            return _FakeHttpResponse(
                {
                    "sha": expected,
                    "encoding": "base64",
                    "content": base64.b64encode(b"tampered").decode("ascii"),
                }
            )

        with self.assertRaisesRegex(ValueError, "SHA mismatch"):
            fetch_github_blob_file("pyproject.toml", opener=fake_opener)

    def test_powershell_blob_sync_reuses_unchanged_and_falls_back_to_proxy(self):
        unchanged_bytes = b"unchanged wheel payload\x00\xff"
        updated_bytes = b"new script content\r\n"
        empty_bytes = b""
        unchanged_sha = compute_git_blob_sha1(unchanged_bytes)
        updated_sha = compute_git_blob_sha1(updated_bytes)
        empty_sha = compute_git_blob_sha1(empty_bytes)

        ps_test = rf"""
$ErrorActionPreference = 'Stop'
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    '{REPO_ROOT / "setup.ps1"}', [ref]$null, [ref]$null
)
$installErrors = $null
$null = [System.Management.Automation.Language.Parser]::ParseFile(
    '{REPO_ROOT / "install.ps1"}', [ref]$null, [ref]$installErrors
)
if ($installErrors.Count -gt 0) {{ throw "install.ps1 parse errors: $installErrors" }}

$syncAst = $ast.FindAll({{
    param($n)
    $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Sync-RepositoryFromBlobs'
}}, $false) | Select-Object -First 1
if (-not $syncAst) {{ throw 'Sync-RepositoryFromBlobs not found in setup.ps1' }}
Invoke-Expression $syncAst.Extent.Text

$calls = [System.Collections.Generic.List[string]]::new()
$treeJson = @{{
    truncated = $false
    tree = @(
        @{{ path = 'packages/pkg.whl'; type = 'blob'; sha = '{unchanged_sha}' }},
        @{{ path = 'src/main.py';      type = 'blob'; sha = '{updated_sha}' }},
        @{{ path = 'src/__init__.py';  type = 'blob'; sha = '{empty_sha}' }}
    )
}} | ConvertTo-Json -Depth 5

$updatedBlobJson = @{{
    sha = '{updated_sha}'
    encoding = 'base64'
    content = '{base64.b64encode(updated_bytes).decode("ascii")}'
}} | ConvertTo-Json

$emptyBlobJson = @{{
    sha = '{empty_sha}'
    encoding = 'base64'
    content = ''
}} | ConvertTo-Json

$getter = {{
    param($url, $headers)
    $calls.Add($url)
    if ($url -eq 'https://api.github.com/repos/test/repo/git/trees/home?recursive=1') {{
        return @{{ Content = $treeJson; Remaining = '5' }}
    }}
    if ($url -eq 'https://api.github.com/repos/test/repo/git/blobs/{updated_sha}') {{
        throw 'API rate limit exceeded for 1.2.3.4'
    }}
    if ($url -eq 'https://gh-proxy.org/https://api.github.com/repos/test/repo/git/blobs/{updated_sha}') {{
        return @{{ Content = $updatedBlobJson; Remaining = '1500' }}
    }}
    if ($url -eq 'https://gh-proxy.org/https://api.github.com/repos/test/repo/git/blobs/{empty_sha}') {{
        return @{{ Content = $emptyBlobJson; Remaining = '1499' }}
    }}
    throw "Unexpected URL: $url"
}}

$res = Sync-RepositoryFromBlobs -ProjectRoot $env:TEST_PROJ -StagingDir $env:TEST_STAGE -Repo 'test/repo' -Branch 'home' -HttpGetter $getter
@{{
    Res = $res
    Calls = @($calls)
}} | ConvertTo-Json -Depth 5
"""
        with TemporaryDirectory() as directory:
            proj = Path(directory) / "proj"
            stage = Path(directory) / "stage"
            (proj / "packages").mkdir(parents=True)
            (proj / "packages" / "pkg.whl").write_bytes(unchanged_bytes)
            (proj / "src").mkdir(parents=True)
            (proj / "src" / "main.py").write_bytes(b"old script")

            env = dict(**__import__("os").environ)
            env["TEST_PROJ"] = str(proj)
            env["TEST_STAGE"] = str(stage)
            completed = subprocess.run(
                ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps_test],
                capture_output=True,
                text=True,
                env=env,
                check=True,
            )
            parsed = json.loads(completed.stdout)
            res = parsed["Res"]
            self.assertTrue(res["Success"])
            self.assertEqual(res["TotalFiles"], 3)
            self.assertEqual(res["Reused"], 1)
            self.assertEqual(res["Downloaded"], 2)
            self.assertTrue(res["UsedProxy"])
            self.assertEqual((stage / "packages" / "pkg.whl").read_bytes(), unchanged_bytes)
            self.assertEqual((stage / "src" / "main.py").read_bytes(), updated_bytes)
            self.assertEqual((stage / "src" / "__init__.py").read_bytes(), empty_bytes)
            self.assertNotIn(
                f"https://api.github.com/repos/test/repo/git/blobs/{unchanged_sha}",
                parsed["Calls"],
            )
            self.assertIn(
                f"https://gh-proxy.org/https://api.github.com/repos/test/repo/git/blobs/{updated_sha}",
                parsed["Calls"],
            )
            self.assertNotIn(
                f"https://api.github.com/repos/test/repo/git/blobs/{empty_sha}",
                parsed["Calls"],
            )

    def test_powershell_falls_back_to_tar_gz_as_last_resort(self):
        ps_test = rf"""
$ErrorActionPreference = 'Stop'
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    '{REPO_ROOT / "setup.ps1"}', [ref]$null, [ref]$null
)
$installErrors = $null
$null = [System.Management.Automation.Language.Parser]::ParseFile(
    '{REPO_ROOT / "install.ps1"}', [ref]$null, [ref]$installErrors
)
if ($installErrors.Count -gt 0) {{ throw "install.ps1 parse errors: $installErrors" }}

$syncAst = $ast.FindAll({{
    param($n)
    $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Sync-RepositoryFromBlobs'
}}, $false) | Select-Object -First 1
Invoke-Expression $syncAst.Extent.Text

$tarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
$tarSrcRoot = Join-Path $env:TEST_ROOT 'tar_src'
$wrappedDir = Join-Path $tarSrcRoot 'SilentSheet-Ultimatix-home\src'
New-Item -ItemType Directory -Path $wrappedDir -Force | Out-Null
[System.IO.File]::WriteAllText((Join-Path $tarSrcRoot 'SilentSheet-Ultimatix-home\.gitignore'), "*.pyc`n")
[System.IO.File]::WriteAllText((Join-Path $wrappedDir 'app.py'), "print('from tar.gz')`n")
$builtTar = Join-Path $env:TEST_ROOT 'sample.tar.gz'
& $tarExe -czf $builtTar -C $tarSrcRoot 'SilentSheet-Ultimatix-home'

$apiCalls = [System.Collections.Generic.List[string]]::new()
$tarCalls = [System.Collections.Generic.List[string]]::new()

$failingBlobGetter = {{
    param($url, $headers)
    $apiCalls.Add($url)
    throw 'API rate limit exceeded'
}}

$tarDownloader = {{
    param($url, $outFile, $headers)
    $tarCalls.Add($url)
    if ($url -eq 'https://gh-proxy.org/https://github.com/test/repo/archive/refs/heads/home.tar.gz') {{
        Copy-Item -LiteralPath $builtTar -Destination $outFile -Force
        return
    }}
    throw "Simulated failure for $url"
}}

$projDir = Join-Path $env:TEST_ROOT 'proj'
$stageDir = Join-Path $env:TEST_ROOT 'stage'
New-Item -ItemType Directory -Path $projDir -Force | Out-Null

$res = Sync-RepositoryFromBlobs `
    -ProjectRoot $projDir `
    -StagingDir $stageDir `
    -Repo 'test/repo' `
    -Branch 'home' `
    -HttpGetter $failingBlobGetter `
    -TarballDownloader $tarDownloader

@{{
    Res = $res
    ApiCalls = @($apiCalls)
    TarCalls = @($tarCalls)
}} | ConvertTo-Json -Depth 5
"""
        with TemporaryDirectory() as directory:
            env = dict(**__import__("os").environ, TEST_ROOT=directory)
            completed = subprocess.run(
                ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", ps_test],
                capture_output=True,
                text=True,
                env=env,
                check=True,
            )
            parsed = json.loads(completed.stdout)
            res = parsed["Res"]
            self.assertTrue(res["Success"])
            self.assertTrue(res["UsedTarball"])
            self.assertTrue(res["UsedProxy"])
            self.assertEqual(res["TotalFiles"], 2)
            self.assertEqual(
                parsed["TarCalls"],
                [
                    "https://github.com/test/repo/archive/refs/heads/home.tar.gz",
                    "https://codeload.github.com/test/repo/tar.gz/refs/heads/home",
                    "https://api.github.com/repos/test/repo/tarball/home",
                    "https://gh-proxy.org/https://github.com/test/repo/archive/refs/heads/home.tar.gz",
                ],
            )
            stage = Path(directory) / "stage"
            self.assertEqual((stage / ".gitignore").read_text(encoding="utf-8"), "*.pyc\n")
            self.assertEqual((stage / "src" / "app.py").read_text(encoding="utf-8"), "print('from tar.gz')\n")

    def test_readme_one_liners_parse_cleanly(self):
        readme_text = (REPO_ROOT / "Readme.md").read_text(encoding="utf-8")
        quick_install = readme_text.split("## Quick Install", 1)[1].split("### ", 1)[0]
        commands = [
            m.strip()
            for m in re.findall(r"```powershell\s*\n([^\n]+)\n```", quick_install)
        ]
        self.assertEqual(
            commands,
            [
                'powershell -ExecutionPolicy Bypass -c "irm https://raw.githubusercontent.com/zpratikpathak/SilentSheet-Ultimatix/home/install.ps1 | iex"',
                'powershell -ExecutionPolicy Bypass -c "irm https://gh-proxy.org/https://raw.githubusercontent.com/zpratikpathak/SilentSheet-Ultimatix/home/install.ps1 | iex"',
            ],
        )


if __name__ == "__main__":
    unittest.main()

"""Write repos.json for the knot homepage.

Lists the knot's repos (one request), and only for repos whose atproto rev
changed since the last run (the knot bumps it on every push) asks the knot
for the manifest, the branches (newest commit time) and the languages. The
result is one static file the homepage loads instead of querying every repo
itself, which the knot's per-client rate limit wouldn't allow.
"""

import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime
from pathlib import Path

KNOT = os.environ["KNOT_URL"]  # local knot, e.g. http://127.0.0.1:5555
OUT = Path(os.environ["STATE_DIRECTORY"]) / "repos.json"
# Bump the version when describe() changes, to re-read every repo once.
STATE = Path(os.environ["STATE_DIRECTORY"]) / "state-v2.json"
PACE = 0.12  # stays under the knot's 10 requests/s for unauthenticated peers
# Languages are computed after a push and don't bump the rev, so entries are
# also re-read after this long.
MAX_AGE = 6 * 3600


def xrpc(method, **params):
    url = f"{KNOT}/xrpc/{method}?{urllib.parse.urlencode(params)}"
    for attempt in range(6):
        time.sleep(PACE)
        try:
            with urllib.request.urlopen(url, timeout=60) as res:
                return json.loads(res.read())
        except urllib.error.HTTPError as err:
            if err.code == 429:
                time.sleep(float(err.headers.get("Retry-After") or 2 ** attempt))
                continue
            if err.code == 404:
                return None
            raise
    raise RuntimeError(f"{method}: still rate limited")


def list_repos():
    repos, cursor = [], None
    while True:
        params = {"limit": 1000}
        if cursor:
            params["cursor"] = cursor
        page = xrpc("com.atproto.sync.listRepos", **params)
        repos.extend(page["repos"])
        cursor = page.get("cursor")
        if not cursor:
            return repos


def describe(did):
    records = (xrpc("com.atproto.repo.listRecords", repo=did, collection="org.tangled.repo.manifest", limit=1) or {}).get("records", [])
    manifest = records[0]["value"] if records else None
    if not manifest or not manifest.get("declaration", {}).get("name"):
        return None  # nothing to show without a name
    listing = xrpc("org.tangled.git.listBranches", repo=did, limit=100) or {}
    branches = listing.get("branches", [])
    # The default branch's head, as GitHub shows it; side branches (bots,
    # stale PRs) would make old projects look active. Newest branch only if
    # the default branch is missing.
    default = [b for b in branches if b.get("name") == listing.get("defaultBranch")]
    times = [b["committer"]["when"] for b in (default or branches) if (b.get("committer") or {}).get("when")]
    languages = (xrpc("org.tangled.git.listLanguages", repo=did) or {}).get("languages", [])
    return {
        "did": did,
        "name": manifest["declaration"]["name"],
        "owner": manifest["declaration"].get("owner"),
        "description": manifest.get("description"),
        "website": manifest.get("website"),
        "topics": manifest.get("topics"),
        "createdAt": manifest.get("createdAt"),
        # Stamps carry offsets, so compare instants.
        "pushedAt": max(times, key=datetime.fromisoformat) if times else None,
        "languages": [lang for lang in languages if lang.get("size", 0) > 0],
    }


def main():
    state = json.loads(STATE.read_text()) if STATE.exists() else {}
    fresh = {}
    changed = failed = 0
    for repo in list_repos():
        did, rev = repo["did"], repo.get("rev")
        cached = state.get(did)
        if cached and cached["rev"] == rev and time.time() - cached.get("checked", 0) < MAX_AGE:
            fresh[did] = cached
            continue
        try:
            fresh[did] = {"rev": rev, "checked": time.time(), "repo": describe(did)}
            changed += 1
        except (OSError, RuntimeError, ValueError) as err:
            # Keep what we had (stale rev, so it is retried next run).
            print(f"{did}: {err}", flush=True)
            failed += 1
            if cached:
                fresh[did] = cached
    if changed or set(fresh) != set(state) or not OUT.exists():
        repos = [entry["repo"] for entry in fresh.values() if entry["repo"]]
        tmp = OUT.with_suffix(".tmp")
        tmp.write_text(json.dumps({"repos": repos}, separators=(",", ":")))
        tmp.chmod(0o644)
        tmp.replace(OUT)
        STATE.write_text(json.dumps(fresh))
    print(f"{len(fresh)} repos, {changed} refreshed, {failed} failed", flush=True)


if __name__ == "__main__":
    main()

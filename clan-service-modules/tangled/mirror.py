"""Mirror a GitHub user's public repositories onto a Tangled knot.

One run:
  1. Ask GitHub which repos changed. Normally that is page 1 of the user's
     repos sorted by last push, sent with the previous ETag; GitHub answers
     304 when nothing changed. Once a day (or with no state yet) every page
     is listed instead, to catch anything page 1 missed.
  2. For each repo whose pushed_at differs from what was last mirrored:
     fetch only new objects into a local bare clone, create the Tangled repo
     if it doesn't exist yet, and push branches and tags (pruning deleted
     ones) to the knot.

Configuration comes from the environment (see the NixOS module), the atproto
app password from $CREDENTIALS_DIRECTORY/app-password. State lives in
$STATE_DIRECTORY.
"""

import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

GITHUB_USER = os.environ["GITHUB_USER"]
OWNER = os.environ["OWNER_DID"]
KNOT = os.environ["KNOT_HOST"]
KNOT_DID = f"did:web:{KNOT}"
FORKS = set(json.loads(os.environ.get("FORKS", "[]")))
EXCLUDE = set(json.loads(os.environ.get("EXCLUDE", "[]")))
STATE_DIR = Path(os.environ["STATE_DIRECTORY"])
STATE_FILE = STATE_DIR / "state.json"
REPOS_DIR = STATE_DIR / "repos"
FULL_SCAN_EVERY = 24 * 3600
RETRY_FAILED_AFTER = 30 * 60
MANIFEST = "org.tangled.repo.manifest"
UA = "tangled-mirror (+https://" + KNOT + ")"


def log(msg):
    print(msg, flush=True)


def now():
    return time.time()


def http(method, url, *, headers=None, body=None):
    """Returns (status, headers, parsed JSON or None)."""
    data = None
    headers = {"User-Agent": UA, **(headers or {})}
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=60) as res:
            raw = res.read()
            return res.status, res.headers, json.loads(raw) if raw else None
    except urllib.error.HTTPError as err:
        raw = err.read()
        try:
            payload = json.loads(raw) if raw else None
        except ValueError:
            payload = {"message": raw.decode(errors="replace")}
        return err.code, err.headers, payload


# --- GitHub -----------------------------------------------------------------

def github_page(sort, page, etag=None):
    """One page of the user's repos, newest first by `sort`; body is None on 304."""
    query = urllib.parse.urlencode({
        "type": "owner",
        "sort": sort,
        "direction": "desc",
        "per_page": 100,
        "page": page,
    })
    headers = {"Accept": "application/vnd.github+json"}
    if etag:
        headers["If-None-Match"] = etag
    status, res_headers, body = http("GET", f"https://api.github.com/users/{GITHUB_USER}/repos?{query}", headers=headers)
    if status == 304:
        return None, etag, False
    if status != 200:
        raise RuntimeError(f"GitHub list ({sort}) page {page}: {status} {body}")
    has_next = 'rel="next"' in (res_headers.get("Link") or "")
    return body, res_headers.get("ETag"), has_next


def wanted(repo):
    if repo["private"] or repo["name"] in EXCLUDE:
        return False
    return not repo["fork"] or repo["name"] in FORKS


def github_parent(name):
    status, _, body = http("GET", f"https://api.github.com/repos/{GITHUB_USER}/{name}",
                           headers={"Accept": "application/vnd.github+json"})
    if status != 200:
        return None
    return (body.get("parent") or {}).get("full_name")


# --- atproto / knot -----------------------------------------------------------

class Skip(Exception):
    """A problem retrying won't fix; the repo is skipped until excluded or fixed by hand."""


class Atproto:
    """PDS session from the app password, created only when there is work."""

    def __init__(self):
        self._session = None
        self._created = 0
        self._pds = None

    def pds(self):
        if not self._pds:
            status, _, doc = http("GET", f"https://plc.directory/{OWNER}")
            if status != 200:
                raise RuntimeError(f"plc.directory: {status}")
            self._pds = next(s["serviceEndpoint"] for s in doc["service"] if s["id"] == "#atproto_pds")
        return self._pds

    def token(self):
        if not self._session or now() - self._created > 3600:
            password = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "app-password").read_text().strip()
            status, _, body = http("POST", f"{self.pds()}/xrpc/com.atproto.server.createSession",
                                   body={"identifier": OWNER, "password": password})
            if status != 200:
                raise RuntimeError(f"createSession: {status} {body}")
            self._session, self._created = body["accessJwt"], now()
        return self._session

    # Knots reject service tokens that live longer than 300 s. Most methods
    # take tokens addressed to the knot; record writes into a repo take
    # tokens addressed to that repo's DID.
    def service_auth(self, lxm, ttl=240, aud=KNOT_DID):
        query = urllib.parse.urlencode({"aud": aud, "lxm": lxm, "exp": int(now()) + ttl})
        status, _, body = http("GET", f"{self.pds()}/xrpc/com.atproto.server.getServiceAuth?{query}",
                               headers={"Authorization": f"Bearer {self.token()}"})
        if status != 200:
            raise RuntimeError(f"getServiceAuth {lxm}: {status} {body}")
        return body["token"]

    def put_declaration(self, name, repo_did):
        # Makes the repo show up under the owner on Tangled.
        status, _, body = http("POST", f"{self.pds()}/xrpc/com.atproto.repo.putRecord",
                               headers={"Authorization": f"Bearer {self.token()}"},
                               body={
                                   "repo": OWNER,
                                   "collection": "org.tangled.repo.declaration",
                                   "rkey": name.lower(),
                                   "record": {
                                       "$type": "org.tangled.repo.declaration",
                                       "repo": repo_did,
                                       "createdAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                                   },
                               })
        if status != 200:
            raise RuntimeError(f"putRecord declaration {name}: {status} {body}")


def existing_repo_did(name):
    query = urllib.parse.urlencode({"owner": OWNER, "name": name})
    status, _, body = http("GET", f"https://api.tangled.org/xrpc/org.tangled.repo.getRepoByName?{query}")
    if status != 200:
        return None, None
    return body["uri"].split("/")[2], body.get("knot")


def desired_meta(meta):
    """Description and topics the Tangled repo should carry, from GitHub's."""
    description = meta.get("description") or ""
    if meta.get("parent"):
        description = f"Fork of {meta['parent']}" + (f": {description}" if description else "")
    return {
        "description": description[:140] or None,
        "topics": [t[:50] for t in meta.get("topics") or []][:50],
    }


def knot_manifest(did):
    """The repo's current manifest record on the knot: (cid, value)."""
    query = urllib.parse.urlencode({"repo": did, "collection": MANIFEST, "limit": 1})
    for attempt in range(5):
        status, headers, body = http("GET", f"https://{KNOT}/xrpc/com.atproto.repo.listRecords?{query}")
        if status != 429:
            break
        time.sleep(float(headers.get("Retry-After") or 2 ** attempt))
    if status != 200 or not body.get("records"):
        raise RuntimeError(f"reading manifest of {did}: {status} {body}")
    record = body["records"][0]
    return record["cid"], record["value"]


def update_manifest(atp, did, want):
    """Writes description and topics into the manifest; True if it changed."""
    cid, value = knot_manifest(did)
    have = {"description": value.get("description"), "topics": value.get("topics") or []}
    if have == want:
        return False
    record = {k: v for k, v in value.items() if k not in ("description", "topics")}
    if want["description"]:
        record["description"] = want["description"]
    if want["topics"]:
        record["topics"] = want["topics"]
    token = atp.service_auth("com.atproto.repo.putRecord", ttl=60, aud=did)
    status, _, body = http("POST", f"https://{KNOT}/xrpc/com.atproto.repo.putRecord",
                           headers={"Authorization": f"Bearer {token}"},
                           body={"repo": did, "collection": MANIFEST, "rkey": "self",
                                 "swapRecord": cid, "record": record})
    if status != 200:
        raise RuntimeError(f"putRecord manifest: {status} {body}")
    return True


def create_repo(atp, name, meta):
    want = desired_meta(meta)
    record = {
        "name": name,
        "defaultBranch": meta.get("default_branch") or "main",
        "website": meta["html_url"],
        "topics": want["topics"],
    }
    if want["description"]:
        record["description"] = want["description"]
    token = atp.service_auth("org.tangled.repo.createRepo", ttl=60)
    status, _, body = http("POST", f"https://{KNOT}/xrpc/org.tangled.repo.createRepo",
                           headers={"Authorization": f"Bearer {token}"}, body=record)
    if status == 409:
        did, knot = existing_repo_did(name)
        if did and knot == KNOT:
            log(f"{name}: already exists on {KNOT} as {did}, adopting it")
            return did
        raise Skip(f"name already taken on Tangled (knot {knot}); add it to mirror.exclude or rename it")
    if status != 200 or not (body or {}).get("did"):
        raise RuntimeError(f"createRepo {name}: {status} {body}")
    return body["did"]


# --- git ----------------------------------------------------------------------

REFSPECS = ["+refs/heads/*:refs/heads/*", "+refs/tags/*:refs/tags/*"]


def git(*args, cwd=None):
    subprocess.run(["git", *args], cwd=cwd, check=True)


def fetch(name):
    path = REPOS_DIR / f"{name}.git"
    if not path.exists():
        git("init", "--quiet", "--bare", "--object-format=sha1", str(path))
    # Only objects that are new since the last run are transferred.
    git("fetch", "--quiet", "--prune", "--no-tags", f"https://github.com/{GITHUB_USER}/{name}.git", *REFSPECS, cwd=path)
    has_refs = subprocess.run(["git", "for-each-ref", "--count=1"], cwd=path,
                              capture_output=True, text=True, check=True).stdout.strip()
    return path, bool(has_refs)


def push(atp, path, repo_did):
    token = atp.service_auth("org.tangled.git.receivePack")
    # Mirrors skip CI; --prune deletes branches/tags that are gone on GitHub.
    git("-c", f"http.extraHeader=Authorization: Bearer {token}",
        "push", "--quiet", "--prune", "-o", "skip-ci",
        f"https://{KNOT}/{repo_did}", "refs/heads/*:refs/heads/*", "refs/tags/*:refs/tags/*", cwd=path)


# --- main ---------------------------------------------------------------------

def load_state():
    if STATE_FILE.exists():
        return json.loads(STATE_FILE.read_text())
    return {"etag": None, "last_full_scan": 0, "repos": {}}


def save_state(state):
    tmp = STATE_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=2, sort_keys=True))
    tmp.replace(STATE_FILE)


def discover(state):
    """Updates state["repos"] with GitHub's view; returns False if nothing changed.

    Normally: page 1 by last push every run, and page 1 by last update
    (description, topics, ...) every fifth run, each with its ETag so an
    unchanged answer is a 304. Pushes don't bump updated_at and metadata
    edits don't bump pushed_at, hence both. Once a day every page instead.
    """
    etags = state.setdefault("etags", {})
    state["runs"] = state.get("runs", 0) + 1
    full = now() - state["last_full_scan"] > FULL_SCAN_EVERY
    listed = []
    if full:
        page, has_next = 1, True
        while has_next:
            body, etag, has_next = github_page("pushed", page)
            if page == 1:
                etags["pushed"] = etag
            listed.extend(body)
            page += 1
    else:
        sorts = ["pushed"] + (["updated"] if state["runs"] % 5 == 0 else [])
        for sort in sorts:
            body, etags[sort], _ = github_page(sort, 1, etags.get(sort))
            listed.extend(body or [])
        if not listed:
            return False
    mirrored = [repo for repo in listed if wanted(repo)]
    if full:
        state["last_full_scan"] = now()
        # Deleted, now-private, excluded or un-allowlisted repos stop being
        # synced; their existing mirrors on the knot are left alone.
        names = {repo["name"] for repo in mirrored}
        for name, entry in state["repos"].items():
            entry["listed"] = name in names
    for repo in mirrored:
        entry = state["repos"].setdefault(repo["name"], {})
        entry["listed"] = True
        entry["pushed_at"] = repo["pushed_at"]
        parent = entry.get("meta", {}).get("parent")
        entry["meta"] = {k: repo.get(k) for k in ("description", "default_branch", "html_url", "topics", "fork")}
        if parent:
            entry["meta"]["parent"] = parent
    return True


def sync(atp, name, entry):
    if entry.get("meta", {}).get("fork") and "parent" not in entry["meta"]:
        entry["meta"]["parent"] = github_parent(name)
    want = desired_meta(entry["meta"])
    if entry.get("synced") != entry.get("pushed_at"):
        path, has_refs = fetch(name)
        if not entry.get("did"):
            entry["did"] = create_repo(atp, name, entry["meta"])
            atp.put_declaration(name, entry["did"])
            entry["meta_synced"] = want
            log(f"{name}: created {entry['did']}")
        if has_refs:
            push(atp, path, entry["did"])
        entry["synced"] = entry["pushed_at"]
        log(f"{name}: mirrored ({entry['pushed_at']})")
    if entry.get("meta_synced") != want:
        if update_manifest(atp, entry["did"], want):
            log(f"{name}: updated description/topics")
        entry["meta_synced"] = want
    entry.pop("failed_at", None)


def main():
    REPOS_DIR.mkdir(parents=True, exist_ok=True)
    state = load_state()
    if not discover(state):
        log("GitHub: no changes")
    save_state(state)

    todo = [
        name for name, entry in sorted(state["repos"].items())
        if (entry.get("synced") != entry.get("pushed_at")
            or (entry.get("did") and entry.get("meta_synced") != desired_meta(entry.get("meta", {}))))
        and entry.get("listed", True)
        and not entry.get("skipped")
        and now() - entry.get("failed_at", 0) > RETRY_FAILED_AFTER
    ]
    atp = Atproto()
    failures = 0
    for name in todo:
        entry = state["repos"][name]
        try:
            sync(atp, name, entry)
        except Skip as err:
            entry["skipped"] = str(err)
            log(f"{name}: SKIPPED: {err}")
        except Exception as err:  # keep going with the other repos
            failures += 1
            entry["failed_at"] = now()
            log(f"{name}: FAILED: {err}")
        save_state(state)
    if failures:
        log(f"{failures} of {len(todo)} repos failed; retrying in {RETRY_FAILED_AFTER // 60} min")
        sys.exit(1)


if __name__ == "__main__":
    main()

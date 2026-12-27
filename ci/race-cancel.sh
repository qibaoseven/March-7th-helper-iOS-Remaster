#!/usr/bin/env python3
"""Cancel active competing iOS build runs once this build has succeeded.

Both workflows call this after their build step passes. The first platform to
produce an IPA cancels the still-running build of the other platform, so the
faster runner always wins while a failing build never kills a healthy one.
"""
import json
import os
import sys
import urllib.request

other_workflow = sys.argv[1]
token = os.environ.get("GH_TOKEN", "")
repo = os.environ.get("GITHUB_REPOSITORY", "")
my_id = int(os.environ.get("GITHUB_RUN_ID", "0") or "0")
api = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")


def request(path, method="GET"):
    req = urllib.request.Request(api + path, method=method)
    req.add_header("Accept", "application/vnd.github+json")
    req.add_header("X-GitHub-Api-Version", "2022-11-28")
    if token:
        req.add_header("Authorization", "Bearer " + token)
    with urllib.request.urlopen(req, timeout=25) as resp:
        body = resp.read().decode("utf-8", "replace")
        return json.loads(body) if body.strip() else {}


def is_active(run):
    return run.get("status") in ("queued", "in_progress", "waiting", "pending", "requested", "action_required")


if not repo:
    print("[race] missing GITHUB_REPOSITORY; skip", flush=True)
    sys.exit(0)

try:
    runs = request(f"/repos/{repo}/actions/workflows/{other_workflow}/runs?per_page=30").get("workflow_runs", [])
except Exception as exc:
    print(f"[race] GitHub API unavailable: {exc}", flush=True)
    sys.exit(0)

for r in runs:
    rid = r.get("id")
    if not rid or rid == my_id or not is_active(r):
        continue
    print(f"[race] my run {my_id} already succeeded; cancelling slower run {rid} ({r.get('status')}) of {other_workflow}", flush=True)
    try:
        request(f"/repos/{repo}/actions/runs/{rid}/cancel", method="POST")
        print(f"[race] cancel requested for {rid}", flush=True)
    except Exception as exc:
        print(f"[race] cancel {rid} failed: {exc}", flush=True)

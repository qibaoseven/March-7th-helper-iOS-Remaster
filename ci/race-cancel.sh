#!/usr/bin/env python3
"""Cancel the slower competing iOS build.

Both the macOS and Linux workflows call this right after checkout. Whichever
job actually started running first wins; if both started in the same second,
the lower workflow run id wins. The loser cancels itself, the winner cancels
the other workflow's queued/running runs.
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request

my_workflow, other_workflow = sys.argv[1], sys.argv[2]
token = os.environ.get("GH_TOKEN", "")
repo = os.environ.get("GITHUB_REPOSITORY", "")
try:
    my_id = int(os.environ.get("GITHUB_RUN_ID", "0"))
except ValueError:
    my_id = 0
api = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")


def request(path, method="GET"):
    url = api + path
    req = urllib.request.Request(url, method=method)
    req.add_header("Accept", "application/vnd.github+json")
    req.add_header("X-GitHub-Api-Version", "2022-11-28")
    if token:
        req.add_header("Authorization", "Bearer " + token)
    with urllib.request.urlopen(req, timeout=25) as resp:
        body = resp.read().decode("utf-8", "replace")
        return json.loads(body) if body.strip() else {}


def job_start(run_id):
    """Return (sort_key, started_at) for the earliest running job of a run.
    Queued jobs have no started_at and sort after every started job."""
    try:
        data = request(f"/repos/{repo}/actions/runs/{run_id}/jobs?per_page=30")
    except Exception as exc:
        print(f"[race] jobs lookup {run_id} failed: {exc}", flush=True)
        return (9, "9999")
    starts = []
    for job in data.get("jobs", []):
        if job.get("status") in ("in_progress", "completed"):
            st = job.get("started_at")
            if st:
                starts.append(st)
    if starts:
        return (0, min(starts))
    return (1, "")


def is_active(run):
    return run.get("status") in ("queued", "in_progress", "waiting", "pending", "requested", "action_required")


if not repo or not my_id:
    print("[race] missing GITHUB_REPOSITORY / GITHUB_RUN_ID; skip", flush=True)
    sys.exit(0)

# Wait briefly so both workflows have registered their runs in the API.
time.sleep(4)
try:
    mine = request(f"/repos/{repo}/actions/runs/{my_id}")
    my_key = (job_start(my_id), my_id)
    others = request(f"/repos/{repo}/actions/workflows/{other_workflow}/runs?per_page=30").get("workflow_runs", [])
except Exception as exc:
    print(f"[race] GitHub API unavailable, leaving both builds alone: {exc}", flush=True)
    sys.exit(0)

for r in others:
    oid = r.get("id")
    if not oid or oid == my_id or not is_active(r):
        continue
    other_key = (job_start(oid), oid)
    print(f"[race] me={my_id} {my_key} other={oid} {other_key} [{r.get('status')}]", flush=True)
    if my_key <= other_key:
        print(f"[race] I started earlier; cancelling slower run {oid} of {other_workflow}", flush=True)
        try:
            request(f"/repos/{repo}/actions/runs/{oid}/cancel", method="POST")
            print(f"[race] cancel requested for {oid}", flush=True)
        except Exception as exc:
            print(f"[race] cancel {oid} failed: {exc}", flush=True)
    else:
        print(f"[race] other run {oid} started earlier; cancelling myself {my_id}", flush=True)
        try:
            request(f"/repos/{repo}/actions/runs/{my_id}/cancel", method="POST")
        except Exception as exc:
            print(f"[race] self-cancel failed: {exc}", flush=True)
        break

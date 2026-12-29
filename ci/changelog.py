#!/usr/bin/env python3
"""Build the upstream changelog appended to ROM release notes.

Compares the curated crDroid/Lineage/local projects from /build/revisions.txt
with the previous topaz-* release. The previous release stores the SHAs it was
built from in a hidden HTML comment, so the next release can use the GitHub
compare API; releases without that marker (or rewritten histories) fall back to
commit search by author date since the previous release was published.
"""
import argparse
import base64
import datetime as dt
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = "https://api.github.com"
MARKER_RE = re.compile(r"<!--\s*crdroid-revisions:\s*([A-Za-z0-9+/=_-]+)\s*-->")
MAX_PER_REPO = 40
MAX_TOTAL = 200

# (path in the source tree, GitHub repository) - user-visible projects only.
REPOS = [
    ("frameworks/base", "crdroidandroid/android_frameworks_base"),
    ("frameworks/av", "crdroidandroid/android_frameworks_av"),
    ("frameworks/native", "crdroidandroid/android_frameworks_native"),
    ("frameworks/opt/telephony", "crdroidandroid/android_frameworks_opt_telephony"),
    ("packages/apps/Settings", "crdroidandroid/android_packages_apps_Settings"),
    ("packages/apps/Launcher3", "crdroidandroid/android_packages_apps_Launcher3"),
    ("packages/apps/Dialer", "crdroidandroid/android_packages_apps_Dialer"),
    ("packages/apps/Messaging", "crdroidandroid/android_packages_apps_Messaging"),
    ("packages/apps/GameSpace", "crdroidandroid/android_packages_apps_GameSpace"),
    ("packages/apps/KProfiles", "yaap/packages_apps_KProfiles"),
    ("bionic", "crdroidandroid/android_bionic"),
    ("system/core", "crdroidandroid/android_system_core"),
    ("system/sepolicy", "crdroidandroid/android_system_sepolicy"),
    ("build/make", "crdroidandroid/android_build"),
    ("vendor/lineage", "crdroidandroid/android_vendor_crdroid"),
    ("hardware/xiaomi", "LineageOS/android_hardware_xiaomi"),
    ("hardware/dolby", "BaranAspect-Development/android_hardware_dolby"),
    ("device/xiaomi/topaz", "Sype0/android_device_xiaomi_topaz"),
    ("vendor/xiaomi/topaz", "Sype0/android_vendor_xiaomi_topaz"),
    ("device/xiaomi/sepolicy", "Sype0/android_device_xiaomi_sepolicy"),
    ("device/qcom/sepolicy_vndr/sm6225", "Sype0/android_device_qcom_sepolicy_vndr_sm6225"),
    ("hardware/qcom-caf/common", "Sype0/android_hardware_qcom-caf_common"),
    ("vendor/qcom/opensource/vibrator", "Sype0/android_vendor_qcom_opensource_vibrator"),
]

TOKEN = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
WARNED = set()


def warn(msg):
    if msg not in WARNED:
        WARNED.add(msg)
        print(f"[changelog] warning: {msg}", file=sys.stderr)


def api_get(path, accept="application/vnd.github+json", params=None):
    url = path if path.startswith("https://") else API + path
    if params:
        url += "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url)
    req.add_header("Accept", accept)
    req.add_header("User-Agent", "crdroid-changelog")
    if TOKEN:
        req.add_header("Authorization", f"Bearer {TOKEN}")
    try:
        with urllib.request.urlopen(req, timeout=45) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        body = ""
        try:
            body = e.read().decode("utf-8", "replace")[:200]
        except Exception:
            pass
        raise RuntimeError(f"HTTP {e.code} for {url}: {body}") from None
    except (urllib.error.URLError, TimeoutError, ValueError) as e:
        raise RuntimeError(f"{type(e).__name__} for {url}: {e}") from None


def parse_time(value):
    if not value:
        return None
    try:
        return dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None


def load_revisions(path):
    revisions = {}
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                parts = line.split()
                if len(parts) == 2 and re.fullmatch(r"[0-9a-f]{40}", parts[1]):
                    revisions[parts[0]] = parts[1]
    except OSError as e:
        warn(f"cannot read {path}: {e}")
    return revisions


def encode_marker(revisions):
    shas = {path: revisions[path] for path, _ in REPOS if path in revisions}
    if not shas:
        return ""
    blob = base64.b64encode(
        json.dumps(shas, separators=(",", ":")).encode("utf-8")
    ).decode("ascii")
    return f"<!-- crdroid-revisions: {blob} -->"


def decode_marker(body):
    m = MARKER_RE.search(body or "")
    if not m:
        return None
    try:
        data = json.loads(base64.b64decode(m.group(1)).decode("utf-8"))
    except Exception as e:
        warn(f"bad revision marker in previous release: {e}")
        return None
    return data if isinstance(data, dict) else None


def previous_release(repo, current_tag):
    releases = api_get(f"/repos/{repo}/releases", params={"per_page": 100})
    candidates = []
    for rel in releases:
        tag = rel.get("tag_name") or ""
        if rel.get("draft") or rel.get("prerelease"):
            continue
        if not tag.startswith("topaz-") or tag == current_tag:
            continue
        when = parse_time(rel.get("published_at") or rel.get("created_at"))
        if when is None:
            continue
        candidates.append((when, rel))
    if not candidates:
        return None
    candidates.sort(key=lambda x: x[0], reverse=True)
    return candidates[0][1]


def commit_subject(commit):
    message = (commit.get("commit") or {}).get("message") or ""
    subject = message.splitlines()[0].strip() if message else "(no message)"
    subject = " ".join(subject.split())
    if len(subject) > 180:
        subject = subject[:177] + "..."
    author_obj = commit.get("author") or {}
    author = author_obj.get("login") or (commit.get("commit") or {}).get("author", {}).get("name") or "unknown"
    date = parse_time((commit.get("commit") or {}).get("author", {}).get("date"))
    parents = commit.get("parents") or []
    is_merge = len(parents) > 1 or subject.startswith("Merge ")
    return {
        "sha": commit.get("sha", ""),
        "subject": subject,
        "author": author,
        "date": date,
        "url": commit.get("html_url") or f"https://github.com/{'unknown'}/commit/{commit.get('sha', '')}",
        "is_merge": is_merge,
    }


def clean_entries(commits, since=None):
    seen = set()
    entries = []
    for c in commits:
        item = commit_subject(c)
        if not item["sha"] or item["sha"] in seen:
            continue
        seen.add(item["sha"])
        if item["is_merge"]:
            continue
        if since is not None and item["date"] is not None and item["date"] < since:
            continue
        entries.append(item)
    entries.sort(key=lambda e: e["date"] or dt.datetime.min.replace(tzinfo=dt.timezone.utc), reverse=True)
    return entries


def compare_repo(repo, old_sha, new_sha, since):
    data = api_get(f"/repos/{repo}/compare/{old_sha}...{new_sha}")
    commits = data.get("commits") or []
    merge_base = (data.get("merge_base_commit") or {}).get("sha")
    full_url = data.get("html_url") or f"https://github.com/{repo}/compare/{old_sha}...{new_sha}"
    total = int(data.get("total_commits") or len(commits))
    if merge_base == old_sha:
        entries = clean_entries(commits)
        trusted = True
    else:
        # History was rebased/force-pushed (old SHA is not in the new branch):
        # keep only commits authored since the previous release was published.
        entries = clean_entries(commits, since=since)
        trusted = False
    return entries, total, full_url, trusted


def search_page(params):
    # Search API has its own tight rate limit (about 30 requests/minute), and
    # the fallback hits it once per repository. Back off and retry on 403/429.
    delay = 20
    for attempt in range(4):
        try:
            return api_get(
                "/search/commits",
                accept="application/vnd.github.cloak-preview+json",
                params=params,
            )
        except RuntimeError as e:
            if attempt == 3 or not re.search(r"HTTP (403|429)\b", str(e)):
                raise
            warn(f"search rate limited ({e}); retrying in {delay}s")
            time.sleep(delay)
            delay = min(delay * 2, 90)


def search_repo(repo, since_date):
    entries = []
    seen = set()
    total = 0
    for page in (1, 2):
        data = search_page({
            "q": f"repo:{repo} author-date:>={since_date}",
            "sort": "author-date",
            "order": "desc",
            "per_page": 100,
            "page": page,
        })
        total = int(data.get("total_count") or 0)
        items = data.get("items") or []
        for item in items:
            for e in clean_entries([item]):
                if e["sha"] not in seen:
                    seen.add(e["sha"])
                    entries.append(e)
        if len(items) < 100 or page * 100 >= total:
            break
        time.sleep(1)
    return entries, total


def escape_subject(text):
    return (
        text.replace("\\", "\\\\")
        .replace("[", "\\[")
        .replace("]", "\\]")
        .replace("<", "&lt;")
        .replace(">", "&gt;")
    )


def render_repo(path, entries, full_url, total=None, limit=MAX_PER_REPO):
    count = len(entries)
    lines = ["<details>", f"<summary>{path} ({count} commits)</summary>", ""]
    for e in entries[:limit]:
        author = escape_subject(e["author"])
        lines.append(f"- [{escape_subject(e['subject'])}]({e['url']}) — {author}")
    if count > limit:
        lines.append(f"- ... and {count - limit} more commits ([full list]({full_url}))")
    elif limit > 0 and total and total > count:
        lines.append(f"- +{total - count} commits not listed (merge/truncated, [full list]({full_url}))")
    elif limit == 0:
        lines.append(f"- [full list]({full_url})")
    lines += ["", "</details>", ""]
    return "\n".join(lines)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--revisions", default="/build/revisions.txt")
    ap.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "qqqUmo/crdroid_android"))
    ap.add_argument("--tag", default="")
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    revisions = load_revisions(args.revisions)
    marker = encode_marker(revisions)

    out = []
    try:
        prev = previous_release(args.repo, args.tag)
    except Exception as e:
        warn(f"cannot list releases: {e}")
        prev = None

    if prev is None:
        out.append("## Upstream changes\n")
        out.append("No previous topaz-* release found; baseline recorded for the next release.\n")
    else:
        prev_tag = prev.get("tag_name") or "previous"
        prev_body = prev.get("body") or ""
        prev_time = parse_time(prev.get("published_at") or prev.get("created_at"))
        if prev_time is None:
            prev_time = dt.datetime.now(dt.timezone.utc)
        prev_date = prev_time.date().isoformat()
        old_shas = decode_marker(prev_body)
        use_compare = isinstance(old_shas, dict)

        sections = []
        failed = 0
        for path, repo in REPOS:
            new_sha = revisions.get(path)
            if not new_sha:
                continue
            entries = []
            full_url = f"https://github.com/{repo}/commits"
            total = 0
            trusted = True
            old_sha = old_shas.get(path) if use_compare else None
            if old_sha == new_sha and old_sha:
                continue
            used_compare = False
            if old_sha:
                try:
                    entries, total, full_url, trusted = compare_repo(repo, old_sha, new_sha, prev_time)
                    used_compare = True
                except Exception as e:
                    warn(f"compare failed for {repo}, using author-date search: {e}")
            if not used_compare:
                try:
                    entries, total = search_repo(repo, prev_date)
                    full_url = f"https://github.com/{repo}/commits"
                except Exception as e:
                    failed += 1
                    warn(f"commit search failed for {repo}: {e}")
                    continue
            if entries:
                sections.append((path, entries, full_url, total, trusted))

        sections.sort(key=lambda s: (len(s[1]), s[0] != "frameworks/base"), reverse=True)
        total_commits = sum(len(s[1]) for s in sections)
        out.append("## Upstream changes\n")
        if total_commits:
            noun = "repository" if len(sections) == 1 else "repositories"
            out.append(
                f"Compared with `{prev_tag}`: {total_commits} crDroid/Lineage commits "
                f"in {len(sections)} {noun}.\n"
            )
            budget = MAX_TOTAL
            for path, entries, full_url, total, trusted in sections:
                limit = min(MAX_PER_REPO, budget)
                out.append(render_repo(path, entries, full_url, total=total, limit=limit))
                budget -= min(len(entries), limit)
        elif failed:
            out.append(f"Could not fetch upstream changes since `{prev_tag}` (see workflow log).\n")
        else:
            out.append(f"No upstream changes since `{prev_tag}`.\n")

    text = "\n".join(out).rstrip() + "\n"
    if marker:
        text += "\n" + marker + "\n"
    with open(args.out, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)


if __name__ == "__main__":
    main()

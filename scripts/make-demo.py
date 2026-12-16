#!/usr/bin/env python3
"""Builds a demo data folder for BackupTool: invented backups, history and AWS summary, so the
app can be shown (screenshots, a tour) without a real configuration, AWS or any personal file.

    scripts/make-demo.py /Users/Shared/StrataDemo
    BACKUPTOOL_HOME=/Users/Shared/StrataDemo swift run BackupToolApp

`swift run` makes a debug build: the installed app ignores BACKUPTOOL_HOME, so that no other
program can start it, with its Full Disk Access, on a configuration of its own.

A folder outside your home keeps your user name out of the paths the app shows. To stop the
demo, quit that copy of the app (it is a second instance, next to the real one, if open).

What it writes inside the folder:
  home/              an invented home with sources: sparse files, so "40 GB" of videos take
                     almost no disk space
  config.json        eight jobs over those sources; S3 destinations with no certificate
                     or role to get credentials with, so nothing can ever reach AWS; Slack and banners off
  state.json         outcomes, a folder in no backup, a large file left out
  history.jsonl      two weeks of nightly runs and two archive uploads
  aws-storage.json   what the buckets would hold, with the monthly cost
  jobs/<archive>/    the local manifests and catalog of the three archive backups, so Find a
                     file, the restore browser and its Deep Archive estimate work offline:
                     search "iceland" for hits in all three, two versions in Old Drive projects

Scenarios, off by default so the default demo stays all green:
  --guard-alarm      the ransomware case: most of Documents changed in one run, the guard
                     tripped and deleting old backups is on hold until you confirm
  --running JOB      JOB shows as running (overview, menu bar) for --seconds (default 600):
                     a progress file tied to a harmless `sleep`, never a real run; stop it
                     early with the `kill` command printed at the end

Only the standard library; times are relative to now. Run it again to start over.
"""
import argparse
import hashlib
import json
import os
import random
import shutil
import subprocess
import sys
import uuid
from datetime import datetime, timedelta, timezone

GB = 1_000_000_000
MB = 1_000_000
NOW = datetime.now(timezone.utc).replace(microsecond=0)
ACCOUNT = "111122223333"
random.seed(7)


def iso(moment):
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


def write_json(path, value):
    with open(path, "w") as handle:
        json.dump(value, handle, indent=2, sort_keys=True)


def make_file(path, size, age_days):
    """A sparse file of `size` bytes, created and modified `age_days` ago."""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as handle:
        handle.truncate(size)
    stamp = (NOW - timedelta(days=age_days)).timestamp()
    os.utime(path, (stamp, stamp))


def age_folder(path, age_days):
    """Folders dated in the past: macOS moves the creation date back with the modification date."""
    stamp = (NOW - timedelta(days=age_days)).timestamp()
    for root, dirs, _ in os.walk(path, topdown=False):
        for name in dirs:
            os.utime(os.path.join(root, name), (stamp, stamp))
    os.utime(path, (stamp, stamp))


def build_home(home):
    files = {
        "Mail/V10/Inbox.mbox/Messages": [(f"{n}.emlx", random.randint(4_000, 900_000)) for n in range(1, 120)],
        "Mail/V10/Archive.mbox/Messages": [(f"{n}.emlx", random.randint(4_000, 2_000_000)) for n in range(1, 260)],
        "Documents/Work/Clients": [("Proposal 2026.pdf", 2 * MB), ("Contract signed.pdf", 900_000), ("Budget.xlsx", 350_000)],
        "Documents/Work/Reports": [(f"Monthly report {m:02d}.pdf", 1_200_000) for m in range(1, 11)],
        "Documents/Taxes/2025": [("Return.pdf", 800_000), ("Receipts.zip", 45 * MB)],
        "Documents/Notes": [(f"note-{n}.md", 4_000) for n in range(1, 30)],
        "Documents/Old downloads": [("installer.dmg", 380 * MB), ("dataset.csv", 120 * MB)],
        "Projects/website/src": [(f"page{n}.tsx", 6_000) for n in range(1, 25)] + [(".env", 300)],
        "Projects/website/node_modules/react": [("index.js", 90_000), ("cjs.js", 400_000)],
        "Projects/website": [("README.md", 3_000), ("package.json", 1_200)],
        "Projects/mobile-app/lib": [(f"screen_{n}.dart", 9_000) for n in range(1, 18)],
        "Projects/mobile-app/assets": [("model.tflite", 140 * MB)],
        "Projects/scripts": [("backup-notes.sh", 2_000), ("cleanup.py", 4_000)],
        ".config/ssh": [("config", 900), ("known_hosts", 12_000)],
        ".config/editor": [("settings.json", 5_000), ("keybindings.json", 2_000)],
        "Videos/Home/2019": [(f"Holiday {n}.mov", random.randint(2, 6) * GB) for n in range(1, 5)],
        "Videos/Home/2022": [(f"Birthday {n}.mov", random.randint(1, 4) * GB) for n in range(1, 4)],
        "Videos/Trips/Iceland": [(f"Clip {n}.mp4", random.randint(1, 3) * GB) for n in range(1, 7)],
        "Videos/Trips/Japan": [(f"Clip {n}.mp4", random.randint(1, 3) * GB) for n in range(1, 9)],
        "Drive/Photos/2023": [(f"IMG_{n:04d}.jpg", random.randint(2, 7) * MB) for n in range(1, 160)],
        "Drive/Photos/2024": [(f"IMG_{n:04d}.heic", random.randint(1, 4) * MB) for n in range(1, 220)],
        "Drive/Photos/2025": [(f"IMG_{n:04d}.heic", random.randint(1, 4) * MB) for n in range(1, 180)],
        "Drive/Photos/Scans": [(f"scan-{n}.png", 12 * MB) for n in range(1, 20)],
        "Drive/Old Projects/Thesis": [("thesis.pdf", 14 * MB), ("data.zip", 600 * MB)],
        "Drive/Old Projects/Startup": [("pitch.key", 85 * MB), ("financials.xlsx", 2 * MB)],
        "Drive/Shared with me/Team": [("handbook.pdf", 6 * MB)],
        "Drive/Tax 2026": [("invoice-01.pdf", 300_000), ("invoice-02.pdf", 280_000)],
    }
    for folder, entries in files.items():
        for name, size in entries:
            make_file(os.path.join(home, folder, name), size, random.randint(5, 400))
    # Fixed sizes and ages, after the random ones, so the rest of the demo stays as it was.
    for path, size, age in [("Videos/Trips/Iceland/Iceland drone.mp4", 2 * GB, 60),
                            ("Drive/Photos/2024/Iceland panorama.jpg", 9 * MB, 300),
                            ("Drive/Old Projects/Startup/Iceland trip budget.xlsx", 1_600_000, 20)]:
        make_file(os.path.join(home, path), size, age)
    age_folder(home, 30)


def config(home):
    def s3(name, bucket):
        return {"name": name, "kind": "s3", "bucket": f"backup-tool-{bucket}-{ACCOUNT}", "region": "eu-central-1",
                "credentialProcess": ["aws_signing_helper", "credential-process"]}

    def job(name, title, profile, sources, destination, hour=3, **extra):
        schedule = {"kind": "manual"} if profile == "archivio" else {"kind": "daily", "hour": hour, "minute": 0}
        value = {"name": name, "title": title, "profile": profile, "sources": sources, "destination": destination,
                 "schedule": schedule, "excludes": [], "pauseOnBattery": True, "guardCounters": [],
                 "exportContacts": False, "exportBirthdays": False, "largeFileExceptions": []}
        if profile == "attivo":
            value["retention"] = {"daily": 7, "weekly": 4, "monthly": 3}
        if profile == "critico":
            value["retention"] = {"daily": 7, "weekly": 4, "monthly": 0}
        value.update(extra)
        return value

    h = lambda path: os.path.join(home, path)
    regenerable = ["node_modules", ".venv", "build", "dist", ".cache"]
    return {
        "version": 1,
        "ageRecipient": "age1ql3z7hjy54pw3hyww5ayyfg7zqgvc7w3j2elw8zmrj2kg5sfn9aqmcac8p",
        "destinations": [s3("s3-active", "restic"), s3("s3-critical", "critico"), s3("s3-archive", "archive")],
        "jobs": [
            job("mail", "Mail", "attivo", [h("Mail")], "s3-active", hour=2,
                guardCounters=[{"kind": "mailMessages", "path": h("Mail")}]),
            job("documents", "Documents", "attivo", [h("Documents")], "s3-active",
                excludes=[h("Documents/Old downloads")]),
            job("projects", "Projects", "attivo", [h("Projects")], "s3-active", hour=4,
                excludes=regenerable, maxFileMiB=50),
            job("settings", "Keys and settings", "critico", [h(".config")], "s3-critical", hour=1),
            job("contacts", "Contacts", "critico", [], "s3-critical", hour=1,
                guardCounters=[{"kind": "contacts"}], exportContacts=True, exportBirthdays=True),
            job("videos", "Home videos", "archivio", [h("Videos")], "s3-archive",
                priority=[h("Videos/Home")], bundleSizeMiB=2048),
            job("photos", "Photos", "archivio", [h("Drive/Photos")], "s3-archive", bundleSizeMiB=2048),
            job("drive-archive", "Old Drive projects", "archivio", [h("Drive/Old Projects")], "s3-archive",
                bundleSizeMiB=2048),
        ],
        "notifications": {"macOS": False, "slack": False, "digestWeekday": 2, "staleAfterDays": 2},
        "verifyMonthlyGiB": 0,
        "watchedFolders": [h("Drive")],
        "ignoredFolders": [h("Drive/Shared with me")],
    }


def run(job, profile, destination, start, minutes, files, uploaded, stored, outcome="success", problems=(),
        summary=None, trigger="scheduled"):
    return {"id": str(uuid.uuid4()).upper(), "job": job, "profile": profile, "destination": destination,
            "startedAt": iso(start), "finishedAt": iso(start + timedelta(minutes=minutes)), "outcome": outcome,
            "summary": summary or f"{files} new or changed", "problems": list(problems), "bytesUploaded": uploaded,
            "filesSaved": files, "storedBytes": stored, "trigger": trigger, "reference": uuid.uuid4().hex[:8]}


def history():
    records = []
    nightly = [("settings", "critico", "s3-critical", 1, 8 * MB, 40), ("contacts", "critico", "s3-critical", 1, 2 * MB, 2),
               ("mail", "attivo", "s3-active", 2, 4.1 * GB, 300), ("documents", "attivo", "s3-active", 3, 1.9 * GB, 25),
               ("projects", "attivo", "s3-active", 4, 420 * MB, 60)]
    for days in range(14, -1, -1):
        night = (NOW - timedelta(days=days)).replace(hour=0, minute=5, second=0)
        for name, profile, destination, hour, stored, changed in nightly:
            if night + timedelta(hours=hour, minutes=10) > NOW:
                continue  # tonight's runs that have not happened yet
            files = max(1, int(random.gauss(changed, changed / 3)))
            grown = int(stored * (1 + (14 - days) * 0.004))
            record = run(name, profile, destination, night + timedelta(hours=hour), random.randint(1, 9), files,
                         int(grown * random.uniform(0.002, 0.02)), grown,
                         summary=f"{files} saved" if profile == "critico" else None)
            if name == "projects" and days == 2:
                record.update(outcome="warning", problems=["1 file over 50 MB not backed up: mobile-app/assets/model.tflite"])
            records.append(record)
    records.append(run("videos", "archivio", "s3-archive", NOW - timedelta(days=10, hours=6), 410, 24, 62 * GB, 62 * GB,
                       summary="31 bundles uploaded, 24 files", trigger="manual"))
    records.append(run("photos", "archivio", "s3-archive", NOW - timedelta(days=5, hours=3), 95, 578, 2.4 * GB, 2.4 * GB,
                       summary="2 bundles uploaded, 578 files", trigger="manual"))
    records.append(run("drive-archive", "archivio", "s3-archive", NOW - timedelta(days=8), 22, 4, 700 * MB, 700 * MB,
                       summary="1 bundle uploaded, 4 files", trigger="manual"))
    for record in records:
        for field in ("bytesUploaded", "storedBytes"):
            record[field] = int(record[field])
    return sorted(records, key=lambda r: r["finishedAt"])


def state(records, home):
    jobs = {}
    for record in records:
        entry = jobs.setdefault(record["job"], {"counters": {}})
        entry["lastAttempt"] = record["startedAt"]
        entry["lastOutcome"] = record["outcome"]
        entry.setdefault("firstSuccess", record["finishedAt"])
        entry["lastSuccess"] = record["finishedAt"]
        entry["lastVerify"] = iso(NOW - timedelta(days=12))
    jobs["projects"]["skippedLarge"] = {os.path.join(home, "Projects/mobile-app/assets/model.tflite"): 140 * MB}
    jobs["projects"]["largeFiles"] = {}
    jobs["mail"]["counters"] = {"mailMessages": 377}
    return {"jobs": jobs, "notifications": {"sent": {}}, "uncovered": [os.path.join(home, "Drive/Tax 2026")]}


def storage():
    def line(bucket, area, job, objects, size, archive=False, old=0):
        value = {"bucket": f"backup-tool-{bucket}-{ACCOUNT}", "area": area, "job": job, "objects": objects,
                 "bytes": int(size), "oldObjects": old, "oldBytes": int(size * 0.03) if old else 0,
                 "standardBytes": 0 if archive else int(size), "deepArchiveBytes": int(size) if archive else 0,
                 "deepArchiveObjects": objects if archive else 0}
        return value

    return {"checkedAt": iso(NOW - timedelta(days=2)), "problems": [], "lines": [
        line("restic", "restic", "mail", 420, 4.2 * GB, old=36),
        line("restic", "restic", "documents", 160, 1.95 * GB, old=12),
        line("restic", "restic", "projects", 95, 430 * MB, old=8),
        line("critico", "critico", "settings", 11, 90 * MB),
        line("critico", "critico", "contacts", 11, 3 * MB),
        line("archive", "archive", "videos", 62, 62 * GB, archive=True),
        line("archive", "archive", "photos", 4, 2.4 * GB, archive=True),
        line("archive", "archive", "drive-archive", 2, 700 * MB, archive=True),
        line("archive", "history/monthly", "mail", 1, 3.9 * GB, archive=True),
        line("archive", "history/monthly", "documents", 1, 1.8 * GB, archive=True),
        line("archive", "recovery-kit", None, 4, 36 * MB),
    ]}


def archives(root, home, records):
    """Local manifests and catalog of each archive job, as the archive engine leaves them, from
    the files of the invented home; the upload records name the real bundle and file counts."""
    def entry(path, size, modified):
        return {"path": path, "size": size, "modified": iso(modified),
                "sha256": hashlib.sha256(f"{path}{size}{modified}".encode()).hexdigest()}

    def bundles(job, files, created, target):
        stamp = created.strftime("%Y%m%dT%H%M%S")
        groups, current, total = [], [], 0
        for item in files:
            if current and total + item["size"] > target:
                groups.append(current)
                current, total = [], 0
            current.append(item)
            total += item["size"]
        if current:
            groups.append(current)
        return [{"job": job, "bundleId": f"{stamp}-{n:04d}", "createdAt": iso(created),
                 "bundleSHA256": hashlib.sha256(f"{job}{stamp}{n}".encode()).hexdigest(),
                 "bundleSize": int(sum(e["size"] for e in group) * 1.002) + 10_240, "entries": group}
                for n, group in enumerate(groups, 1)]

    def scan(folder, first=None):
        found = []
        for base, _, names in os.walk(os.path.join(home, folder)):
            for name in names:
                path = os.path.join(base, name)
                info = os.stat(path)
                found.append(entry(path, info.st_size, datetime.fromtimestamp(info.st_mtime, timezone.utc)))
        rank = lambda e: (0 if first and e["path"].startswith(os.path.join(home, first) + "/") else 1, e["path"])
        return sorted(found, key=rank)

    target = 2048 * 1024 * 1024
    upload = {r["job"]: r for r in records if r["profile"] == "archivio"}
    budget = os.path.join(home, "Drive/Old Projects/Startup/Iceland trip budget.xlsx")
    # Old Drive projects was first archived 40 days ago, with an older version of the budget.
    earlier = NOW - timedelta(days=40)
    first = run("drive-archive", "archivio", "s3-archive", earlier, 9, 2, 16 * MB, 16 * MB, trigger="manual")
    records.append(first)
    plans = {
        "videos": [(upload["videos"], scan("Videos", first="Videos/Home"))],
        "photos": [(upload["photos"], scan("Drive/Photos"))],
        "drive-archive": [
            (first, [entry(os.path.join(home, "Drive/Old Projects/Thesis/thesis.pdf"), 14 * MB, earlier - timedelta(days=90)),
                     entry(budget, 1_250_000, earlier - timedelta(days=5))]),
            (upload["drive-archive"], [e for e in scan("Drive/Old Projects") if not e["path"].endswith("thesis.pdf")]),
        ],
    }
    for job, uploads in plans.items():
        folder = os.path.join(root, "jobs", job)
        os.makedirs(os.path.join(folder, "manifests"))
        catalog = {}
        for record, files in uploads:
            made = bundles(job, files, datetime.strptime(record["finishedAt"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc),
                           target)
            for manifest in made:
                write_json(os.path.join(folder, "manifests", f"{manifest['bundleId']}.json"), manifest)
                for e in manifest["entries"]:
                    catalog[e["path"]] = {"size": e["size"], "modified": e["modified"], "bundleId": manifest["bundleId"]}
            record["summary"] = f"{len(made)} bundle{'s' if len(made) > 1 else ''} uploaded, {len(files)} files"
            record["filesSaved"] = len(files)
        write_json(os.path.join(folder, "catalog.json"), {"items": catalog})
    records.sort(key=lambda r: r["finishedAt"])


def guard_alarm(records, states, home):
    """The change guard of Documents tripped on last night's run, as the runner records it."""
    files = sum(len(names) for folder, _, names in os.walk(os.path.join(home, "Documents"))
                if "Old downloads" not in folder)
    changed = files - 5
    last = max((r for r in records if r["job"] == "documents"), key=lambda r: r["finishedAt"])
    trip = {"counter": "changedFiles", "previous": files, "current": changed, "at": last["finishedAt"], "kind": "changes"}
    last.update(outcome="warning", filesSaved=changed, summary=f"{changed} new or changed",
                problems=[f"Guard: {changed} of {files} files modified, renamed or deleted since the previous backup. "
                          "Deleting old backups is on hold."])
    states["jobs"]["documents"].update(guardTrip=trip, lastOutcome="warning")


def running(root, job, seconds):
    """A progress file for `job`, alive as long as a `sleep` of `seconds`: the app shows the
    job running and drops it by itself when the sleep ends."""
    sleeper = subprocess.Popen(["/bin/sleep", str(seconds)], start_new_session=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    progress = {"job": job, "message": "Backing up", "fraction": 0.42, "overallFraction": 0.42,
                "startedAt": iso(NOW - timedelta(minutes=4)), "pid": sleeper.pid}
    os.makedirs(os.path.join(root, "progress"), exist_ok=True)
    write_json(os.path.join(root, "progress", f"{job}.json"), progress)
    return sleeper.pid


def main():
    parser = argparse.ArgumentParser(description="Builds a BackupTool demo data folder.")
    parser.add_argument("folder")
    parser.add_argument("--guard-alarm", action="store_true", help="Documents: the change guard tripped")
    parser.add_argument("--running", metavar="JOB", help="show JOB as running, without running anything")
    parser.add_argument("--seconds", type=int, default=600, help="how long --running lasts (default 600)")
    args = parser.parse_args()
    root = os.path.abspath(os.path.expanduser(args.folder))
    real = os.path.expanduser("~/Library/Application Support/BackupTool")
    if os.path.realpath(root) == os.path.realpath(real):
        sys.exit("that is the real data folder: choose another one")
    if os.path.exists(root) and not os.path.exists(os.path.join(root, "home")) and os.listdir(root):
        sys.exit(f"{root} is not empty and is not a demo folder: choose another one")
    home = os.path.join(root, "home")
    jobs = config(home)
    if args.running and args.running not in {job["name"] for job in jobs["jobs"]}:
        sys.exit(f"--running: no job named {args.running}")
    shutil.rmtree(root, ignore_errors=True)
    build_home(home)
    records = history()
    archives(root, home, records)
    states = state(records, home)
    if args.guard_alarm:
        guard_alarm(records, states, home)
    write_json(os.path.join(root, "config.json"), jobs)
    write_json(os.path.join(root, "state.json"), states)
    write_json(os.path.join(root, "aws-storage.json"), storage())
    with open(os.path.join(root, "history.jsonl"), "w") as handle:
        for record in records:
            handle.write(json.dumps(record, sort_keys=True) + "\n")
    print(f"Demo ready in {root}. Open it with:\n  BACKUPTOOL_HOME={root} swift run BackupToolApp")
    if args.running:
        pid = running(root, args.running, args.seconds)
        print(f"{args.running} shows as running for {args.seconds} s. To stop it earlier:\n  kill {pid}")


if __name__ == "__main__":
    main()

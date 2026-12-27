# Strata

**A layered backup for macOS.** Strata protects different kinds of data in different ways —
cheap incremental snapshots for the files you work on, full independent copies for the few
that must never depend on anything else, and a locked cold archive for what you will
rarely need but can never lose — all encrypted on the Mac before anything leaves it, all on
Amazon S3, all visible in one native app.

Designed for a personal setup measured in terabytes, mostly in Deep Archive, for a few dollars
a month of storage.

![Overview window: eight backups in three groups, Active, Critical and Archive, each with its status, last success and schedule (demo data)](docs/images/overview.png)

*All screenshots come from the [demo mode](#try-the-interface-without-aws), with invented data.*

> The app and the command line are called **BackupTool** and `backuptool`: Strata is the
> project's name. This is a personal project shared as it is, without support. It is
> backup software: read *Licence and disclaimer* before trusting your data to it.

---

## Get it

Strata is free and open source (MIT). There is no prebuilt app on purpose: an app that is not
notarised by Apple is blocked by macOS, so you build it yourself from the source, which takes
a few minutes with the Command Line Tools.

```bash
git clone https://github.com/momilla78/strata.git    # or "Download ZIP" on GitHub
cd strata
scripts/build-app.sh
```

To look around first, without an AWS account, open the demo: see
[*Try the interface without AWS*](#try-the-interface-without-aws). To use it for real, follow
*Requirements* and *Setup from scratch*.

## Why layers

One backup strategy does not fit everything:

| Layer | For | How | Kept | S3 class |
|---|---|---|---|---|
| **Active** (`attivo`) | Files that change: documents, mail, configuration, projects | [restic](https://restic.net/): incremental, deduplicated, encrypted | 7 daily, 4 weekly, 3 monthly | Standard |
| **Critical** (`critico`) | A few GB that must not depend on shared blocks | A **full encrypted archive on every run** (`tar` + [age](https://age-encryption.org)), with checksums | 7 daily, 4 weekly | Standard |
| **Archive** (`archivio`) | Static data: videos, photos, old archives | Uploaded **once** in encrypted bundles of ~2 GB, with a manifest per bundle | Until you remove it (180 days minimum) | **Glacier Deep Archive** + **Object Lock** |

- **Why a Critical layer**: with deduplication one block is shared by every snapshot that
  contains it, so one corrupt block damages all of them. A full, independent copy on every
  run removes that dependency, for the few GB where that matters.
- **Why the Archive does not use restic**: restic must read its own indexes, and Deep
  Archive objects cannot be read without a 12–48 hour restore. Bundles in standard formats
  (`tar`, `age`) can be restored **without this tool**: `age -d -i key.txt bundle.tar.age | tar -x`.
- **Monthly history**: once a month a full, compressed, encrypted copy of every Active and
  Critical job goes to Deep Archive. A lifecycle rule keeps 12 monthly copies plus one yearly
  copy for ever: the rotation is done by AWS, and the Mac cannot delete there.

## What it does

- **Native macOS app** (SwiftUI) and **CLI**, sharing one Swift package (`BackupCore`). A
  launchd agent runs the schedule with the app closed, catches up after sleep, pauses on
  battery and keeps the Mac awake while a backup runs.
- **Encryption on the Mac**: restic for Active, age with a public key for Critical and
  Archive. The Mac only needs the public key to back up; the private key is not stored on
  it: a restore asks for it.
- **No stored AWS keys**: the Mac gets temporary credentials through
  **IAM Roles Anywhere**, with a certificate signed by your own CA and a private key that
  cannot be copied out of the Keychain. A stolen copy of the credentials in use expires within hours.
- **Contacts and birthdays** exported as vCard and iCalendar. The notes and photos of the contacts are
  not in the export.
- **Guards against losing what you have**: if the number of mails or contacts drops, or if
  more than 30% of the files change at once (ransomware encrypting in place), deleting old
  backups stops until you confirm from the app. The Archive bucket has Object Lock: not even
  the Mac's credentials, if stolen, can delete it.

  ![Overview saying something needs attention, with the guard tripped on Documents: 39 of 44 files changed since the previous backup, deleting old backups on hold until confirmed, while Mail is backing up at 42% (demo data)](docs/images/guard-alarm.png)

- **Resumable everything**: a journal records each step of an Archive upload, so a run
  stopped by sleep, network or a reboot resumes at the exact part.
- **Google Drive in streaming mode**: online-only files are downloaded while they are
  archived and given back to the cloud in the background, 8 at a time, with free-space
  checks and retries.
- **See what is covered**: scan any folder and see, down to the single file, which backups
  save it (a dot per kind of backup, full or half), what is left out on purpose and what is
  in no backup. Tick what is missing and make a new backup, or add it to an existing one,
  without duplicates by accident. Watched folders are checked on every run and new folders in
  no backup are reported.

  ![What is covered: a scanned home folder as a tree, each folder with coloured dots for the backups that save it, and a summary bar of what is backed up, left out on purpose and in no backup (demo data)](docs/images/coverage.png)

- **Find a file** by name in every backup and every version, and restore the one you want
  into a new folder, never over the original or into a synced folder.

  ![Find a file: a search for iceland lists three files and four versions across three archive backups, each with its date, size and a Restore button (demo data)](docs/images/find-a-file.png)

- **Restore by ticking files** in a tree of any version; for Deep Archive, the app shows
  which bundles, how many GB and the estimated cost first, and extracts only when all are
  ready.
- **Know what it costs**: the *AWS storage* tab lists what every backup takes on S3,
  old versions included, with the monthly cost; the *Contents* tab shows each backup's
  sources by size and what it leaves out.

  ![AWS storage: stored size and estimated monthly cost, split by kind of backup, then a table per backup with objects, size, old versions, storage class and cost per month (demo data)](docs/images/aws-storage.png)

- **Notifications that stay quiet when all is well**: one Slack line for a good night,
  details only for what needs a look, a weekly "still running" line, and a small Lambda
  **watchdog** on AWS that warns if backups stop arriving even when the Mac is gone.
- **Monthly verification** within a download cap that stays inside AWS's free 100 GB, and a
  **recovery kit** (instructions plus the `restic` and `age` binaries) uploaded next to the
  backups.

## Design decisions

The choices that shape Strata, in plain terms:

- **Different data, different protection.** Files you work on every day, a few critical
  ones and an archive you rarely touch have different risks and costs, so each gets its own
  layer instead of one compromise for all.
- **Encrypted before it leaves the Mac.** Amazon stores only data it cannot read; the keys
  stay with you, on paper and in a password manager.
- **No permanent passwords for the cloud.** The Mac proves who it is with a certificate and
  receives access that expires within hours, so there is no stored key to steal.
- **The Mac cannot delete the archive.** AWS Object Lock protects it for its retention
  period: not a bug, not a stolen login on the Mac, not ransomware can remove it. In the
  default GOVERNANCE mode only an account administrator with a special permission can lift
  it; COMPLIANCE mode removes even that.
- **Recoverable without this app.** Archives use standard formats and the restore steps are
  written down next to the backups, so the data does not depend on this project surviving.
- **Built with an AI coding agent, under human control.** The code and tests were written
  with [Claude Code](https://claude.com/claude-code); the author set the requirements and
  the rules (a cost estimate before any cloud spending, every infrastructure change approved
  in advance, each change tried in the installed app before it was accepted) and made every
  design call.

## Architecture

```
                         ┌───────────────────────────────────────────┐
                         │  BackupTool.app  (SwiftUI)                 │
                         │  status · history · restore · coverage     │
                         └───────────────┬───────────────────────────┘
                                         │ same library
                         ┌───────────────▼───────────────────────────┐
  launchd agent ───────► │  BackupCore  (Swift package)               │
  (schedule, catch-up)   │  profiles · retention · guards · journal   │
                         │  notifications · verification · coverage   │
                         └──┬──────────────┬──────────────┬──────────┘
                            │              │              │
                     ┌──────▼─────┐ ┌──────▼──────┐ ┌─────▼────────────┐
                     │  restic    │ │ tar + age   │ │ Contacts and     │
                     │  (Active)  │ │ (Critical,  │ │ birthdays export │
                     │            │ │  Archive)   │ │ (.vcf / .ics)    │
                     └──────┬─────┘ └──────┬──────┘ └──────────────────┘
                            ▼              ▼
              S3 in a dedicated AWS account, temporary credentials
              through IAM Roles Anywhere (certificate in the Keychain)
```

| Folder | Content |
|---|---|
| `Sources/BackupCore` | All the logic: configuration, storage (S3 with its own SigV4 signing, resumable multipart upload), the three profiles, guards, notifications, scheduling, coverage, restore and search |
| `Sources/backuptool` | Command line, also used by the launchd agent |
| `Sources/BackupToolApp` | SwiftUI app: window and menu bar |
| `Tests/BackupCoreTests` | Swift Testing suite, with real restic and age where installed |
| `infra/` | Terraform: buckets, Object Lock, lifecycle, client policy, Roles Anywhere, budget, watchdog |
| `infra/watchdog/` | The watchdog Lambda (Python, standard library only) and its tests |
| `infra/vault/` | **Optional**: Terraform for a second, locked copy in another AWS account, the vault. Daily backups are replicated, the archives you choose are copied with `scripts/copy-to-vault.py` |
| `scripts/` | App bundle build, tests, CA and Mac certificate creation, the `.gitignore` check |
| `docs/RECOVERY.md` | Emergency restore, with and without this tool |

## Requirements

- macOS 14 or later, Apple silicon
- Swift 6 from the Command Line Tools (`xcode-select --install`); full Xcode is not needed
- An administrator account: the configuration and the programs are approved with its password
- restic, age and `aws_signing_helper` come with the app, at the checksums of
  `Support/helpers.lock` (`scripts/update-helpers.sh` changes version). `brew install restic age`
  is needed only for the tests
- An AWS account dedicated to the backups, with SSO access, and Terraform ≥ 1.5.7
- Optional: a Slack incoming webhook for the notifications

## Setup from scratch

**1. Infrastructure** (in your dedicated AWS account, region `eu-central-1` by default):

```bash
cp infra/.env.example infra/.env.local       # fill in: account id, email, owner…
source infra/.env.local
aws sso login --profile backup-tool
infra/bootstrap-state.sh                     # the Terraform state bucket and lock table, once
scripts/create-ca.sh                         # your own CA for Roles Anywhere: key kept off the Mac
eval "$(aws configure export-credentials --profile backup-tool --format env)"
cd infra
terraform init
terraform plan -out=plan
terraform apply plan
cd ..
terraform -chdir=infra output roles_anywhere # put the three ARNs into infra/.env.local
```

**2. The app**:

```bash
scripts/create-signing-identity.sh           # your signing certificate, in its own locked keychain
scripts/build-app.sh
cp -R .build/app/BackupTool.app /Applications/
alias backuptool=/Applications/BackupTool.app/Contents/MacOS/backuptool
backuptool programs install                  # restic, age and the AWS helper, owned by root

source infra/.env.local
scripts/create-mac-certificate.sh            # the Mac's Roles Anywhere certificate
backuptool keys setup                        # shows the age key ONCE: paper + password manager, NOW
backuptool keys recovery                     # shows the restic password: copy that too
backuptool config init                       # asks for the age key; config.json with example jobs
backuptool config approve                    # after editing it: shows it, then asks for the administrator password
backuptool agent install                     # the nightly schedule
```

Open the app **from Finder**, not from the session of an AI agent: an app opened there inherits the
`CLAUDECODE` variable and refuses the approval. It keeps an agent from starting the request by mistake;
it is not a security control (removing the variable is enough). The control is the administrator
password, typed after reading the changes shown.
The approval screen then says so under the *Approve…* button, until the next try.

Then grant **Full Disk Access** to `BackupTool.app` and `Contents/MacOS/backuptool` in
System Settings (needed for Mail, Google Drive and other protected folders). The nightly agent has
its own permissions for Contacts and Calendars: if a job saves them, run it once with
`scripts/run-as-agent.sh <job>` while you are at the Mac, and answer macOS. Edit the
jobs from the app (**+**, **Edit…**) or in `~/Library/Application Support/BackupTool/config.json`.

⚠️ **Without the age key and the restic password the backups cannot be read by anyone.**
Keep the recovery copies off the Mac.

## Configuration

- `infra/.env.local` (never committed; template `infra/.env.example`): account id, state
  bucket, budget email, owner tag, Roles Anywhere ARNs. Terraform refuses to run against the
  organisation's management account.
- `~/Library/Application Support/BackupTool/config.json`: destinations and jobs (sources,
  exclusions, schedule, retention, bandwidth, guards, large-file limits, watched folders).
  Every change is validated, shown, and approved with the administrator password. `BACKUPTOOL_HOME` moves the
  whole data folder for a demo, in debug builds only: the installed app ignores it.
- Slack is optional: `backuptool keys slack` saves the webhook; then `backuptool run <job>` on a small
  job, and check that its message arrives. The watchdog has its own webhook, with its own check: see
  the top of `infra/watchdog.tf`.
- Keychain (service `BackupTool`): the restic password and the Slack webhook. The age private
  key is not stored.

## Usage

```bash
backuptool status                  # every job, and folders in no backup
backuptool run <job>               # run a job now
backuptool search "report.pdf"     # a file in every backup and version
backuptool points <job>            # restore points
backuptool restore <job> <point> ~/Restore [--path /Users/…/file]
backuptool storage                 # what is on S3, by backup, with the monthly cost
backuptool verify <job>            # read part of the data back
```

Restores always go into a new or empty folder.

## Try the interface without AWS

```bash
scripts/make-demo.py /Users/Shared/StrataDemo
BACKUPTOOL_HOME=/Users/Shared/StrataDemo swift run BackupToolApp
```

Eight invented backups, two weeks of history and an AWS summary, over a small invented home
made of sparse files. The demo cannot reach AWS (it has no role to get credentials with)
and sends no notification.

Two optional scenarios: `--guard-alarm` (most of Documents changed in one run: the guard
trips and holds back deleting old backups) and `--running <job> [--seconds N]` (the job shows as
running, tied to a harmless `sleep`, without running anything). The archive backups can be searched and
browsed: try *Find a file* with `iceland`.

## Testing

```bash
scripts/test.sh        # swift test, with the Swift Testing plugin path when needed
```

The whole suite, passed on a commit with no uncommitted changes, leaves `.build/tested-<commit>`.
`scripts/build-app.sh` builds only such a commit: it refuses uncommitted changes, and runs the
tests first if that commit has not passed them yet. The app gets Full Disk Access, so what it is
built from must be committed and tested.

Tests that need restic or age skip themselves if they are not installed. CI runs the
`.gitignore` check, `terraform fmt`/`validate` and the watchdog tests on Linux, and builds the
app and runs the Swift tests, with restic and age, on macOS.

## Costs

Storage is what you pay for: S3 Standard about 0.0245 $/GB-month, Deep Archive about
0.0018 $/GB-month (180 days minimum). Restoring the whole Archive costs a retrieval fee plus
the transfer beyond the free 100 GB a month (about 88 $ for 1 TB at once, much less in
monthly slices). The *AWS storage* tab shows the real figure of your buckets.

## Known limitations

- Apple silicon and macOS 14+ only; built and tested with the Command Line Tools
- The app is signed locally, not notarised: you build it yourself
- **Malicious code running as you can read the Active backups**: the restic password must be
  available at night, so it is in the login Keychain. That means every version kept of mail,
  documents, projects (with their `.env` files) and AI assistant history. Critical and Archive
  backups are out of its reach: see [SECURITY.md](SECURITY.md#known-risk-the-active-backups)
- Without the signing certificate (ad hoc signature) Full Disk Access must be granted again after every build
- Files open for writing can be copied in an inconsistent state (no APFS snapshots yet)
- The content of Google Docs, Sheets and Slides is not saved, only their links
- Restoring from Deep Archive takes 12–48 hours
- Some identifiers are in Italian (`attivo`, `critico`, `archivio`): the
  project started as a personal tool

## Licence and disclaimer

MIT, see [LICENSE](LICENSE). Provided **as is, without any warranty**: test your restores
before you rely on them. Security issues: see [SECURITY.md](SECURITY.md).

Built with [Claude Code](https://claude.com/claude-code).

# Emergency restore — Strata (BackupTool)

This file is in three places: in the repository (`docs/RECOVERY.md`), inside the app, and on
S3 in the `recovery-kit/` folder of the archive bucket, together with the official downloads of
`restic` and `age`. It is for when the Mac is gone, or when BackupTool does not work and
the data must be recovered anyway.

**Follow the copy in the repository or the one inside the app.** The copy in `recovery-kit/` is
for when neither can be reached. Even then, check the kit's downloads against the codes in your
recovery copies or in the repository, never against anything in the kit itself: the Mac's
credentials can overwrite the kit.

There are two ways:

- **Way A**: reinstall BackupTool on a new Mac and restore from the app or the CLI
- **Way B**: recover the files **without BackupTool**, with only `restic`, `age` and access
  to AWS. It works even if BackupTool's code no longer builds

## 1. What you need first

| What | Where you kept it | What for |
|---|---|---|
| **age key** (`AGE-SECRET-KEY-1…`) | Your recovery copies (paper, password manager) | Decrypting Critical and Archive |
| **restic repository password** | Your recovery copies | Reading the Active backups |
| Access to AWS (IAM Identity Center or another login) | Your AWS organisation | Downloading the backups |
| The id of the backup account | Your notes, `infra/.env.local` | The bucket names |
| SHA-256 of the `restic` and `age` downloads | Your recovery copies, and `Support/helpers.lock` in the repository | Checking the programs before you run them (Way B) |
| CA key and its passphrase | Where `scripts/create-ca.sh` told you to keep them | Only to turn the automatic backups back on (Way A, step 7) |

⚠️ **Without the age key and the restic password the backups cannot be read, by anyone.**
AWS sees only encrypted data.

Fixed data:

- Region: `eu-central-1` (unless you changed it in `infra/`)
- Buckets (`<id>` is the account id):
  - `backup-tool-restic-<id>`: Active, restic repositories in `restic/<job>/`
  - `backup-tool-critico-<id>`: Critical, one full archive per day in
    `critico/<job>/<date>.tar.age`
  - `backup-tool-archive-<id>`: Archive, bundles in `archive/<job>/bundles/<id>.tar.age`
    (Deep Archive) and file lists in `archive/<job>/manifests/<id>.json.age` (readable at
    once); the kit in `recovery-kit/`

## 2. Access to AWS from a new Mac

```bash
# Homebrew (https://brew.sh), then:
brew install awscli
aws configure sso          # your SSO portal, the backup account, region eu-central-1
                           # name the profile: backup-tool
aws sso login --profile backup-tool
aws s3 ls --profile backup-tool        # the three buckets must appear
```

Without a terminal, the AWS web console (S3 → bucket → object → *Download*) does the same
things, one at a time.

## Way A — reinstall BackupTool

1. **Tools**: `xcode-select --install`, then `brew install awscli` (restic and age come with the app)
2. **Code**: `git clone` your copy of the repository. If it is not available, recover the
   project folder from the backup with Way B, if a backup holds it
3. **Build**:
   ```bash
   cd strata
   scripts/build-app.sh
   cp -R .build/app/BackupTool.app /Applications/
   alias bt=/Applications/BackupTool.app/Contents/MacOS/backuptool
   bt programs install    # asks for the administrator password
   ```
4. **Put the keys back** (do not create new ones: the backups would become unreadable):
   `bt keys import`, then paste the restic password. The age key is not stored: `config init`,
   the restores of Critical and Archive and `catalog rebuild` ask for it
5. **Configuration**: `bt config init`. If you recovered `infra/.env.local`, run
   `source infra/.env.local` first: account and ARNs go into the file. Otherwise, in
   `~/Library/Application Support/BackupTool/config.json` replace `000000000000` with the
   account id. To restore, SSO access is enough: in every S3 destination put
   ```json
   "credentialProcess": ["environment"]
   ```
   and in the terminal you restore from, again when the login expires:
   ```bash
   aws sso login --profile backup-tool
   eval "$(aws configure export-credentials --profile backup-tool --format env)"
   ```
   This works in the terminal only, not in the app.

   Then `bt config approve`: it shows the configuration and asks for the administrator password.
   Nothing runs without it, and it is needed again after every change to the file
6. **Restore** (always into a new folder, never over the originals):
   ```bash
   bt catalog rebuild <archive-job>  # Archive only: rebuilds the list of files
   bt points <job>                   # the available restore points
   bt restore <job> <point> ~/Restore
   ```
   For the Archive the first `restore` asks AWS for a temporary copy: it is ready within
   48 hours, then run the same command again
7. **Turn the automatic backups back on**: a new Roles Anywhere certificate for this Mac,
   signed with the CA (`scripts/create-mac-certificate.sh`, see the README). The
   `credentialProcess` goes back to `aws_signing_helper credential-process …` (`config init` writes
   it with the ARNs). Then `bt config approve`, `bt agent install` and *Full
   Disk Access* for BackupTool in System Settings
   Then `scripts/run-as-agent.sh <job>` with the job that saves the contacts, while you are at the
   Mac: the agent has its own permissions for Contacts and Calendars, and at night nobody answers

## Way B — without BackupTool

### Get the programs

`restic` and `age` are the official downloads listed in `Support/helpers.lock`: name, version,
URL, SHA-256. **Check the SHA-256 before running them, against your recovery copies** or
`Support/helpers.lock` in the repository, never against a file of `recovery-kit/`. The Mac's
credentials can overwrite the kit, and stolen ones could put there another program, the one you
then give the age key to.

```bash
mkdir ~/kit
cd ~/kit
aws s3 cp s3://backup-tool-archive-<id>/recovery-kit/ . --recursive --profile backup-tool
cat helpers.lock                     # the URLs; the kit has the same files, named as in the URLs
curl -fLO <restic URL>               # from the official site, if it is still there
curl -fLO <age URL>
shasum -a 256 restic_*.bz2 age-*.tar.gz   # compare every character: stop if one differs
bunzip2 -c restic_<version>_darwin_arm64.bz2 > restic
tar -xzOf age-v<version>-darwin-arm64.tar.gz age/age > age
chmod +x restic age
```

If the copy of the kit differs and the official download matches, someone replaced the kit with
the Mac's credentials: use the official one, then follow *If the backups were deleted or
encrypted on S3*. Each version stays in the kit under its own name, so an older checksum
finds its file. Files without a version in the name (`restic`, `age`, `age-keygen`) come from
older builds and cannot be checked: do not use them. `brew install restic age` is the other
safe way: Homebrew checks its own downloads.

The age key goes into a temporary file, readable only by you, deleted at the end:

```bash
install -m 600 /dev/null ~/kit/identity.txt
open -e ~/kit/identity.txt          # paste the AGE-SECRET-KEY-1… line, save and close
```

### Active (restic)

```bash
eval "$(aws configure export-credentials --profile backup-tool --format env)"
export RESTIC_REPOSITORY="s3:https://s3.eu-central-1.amazonaws.com/backup-tool-restic-<id>/restic/<job>"
~/kit/restic snapshots                         # asks for the restic password
~/kit/restic restore latest --target ~/Restore
# a single path: add --include "/Users/<name>/Documents/file.pdf"
```

### Critical: one full archive per day

```bash
aws s3 ls s3://backup-tool-critico-<id>/critico/<job>/ --profile backup-tool   # choose the date
aws s3 cp s3://backup-tool-critico-<id>/critico/<job>/<date>.tar.age . --profile backup-tool
mkdir -p ~/Restore
~/kit/age -d -i ~/kit/identity.txt <date>.tar.age | tar -xf - -C ~/Restore
```

### Archive (Deep Archive)

Bundles in Deep Archive cannot be downloaded directly: first you ask for a temporary copy,
ready within 48 hours. The original stays where it is.

1. **Find the bundle** that holds a file: the lists are small and readable at once
   ```bash
   aws s3 cp s3://backup-tool-archive-<id>/archive/<job>/manifests/ manifests/ --recursive --profile backup-tool
   for f in manifests/*.json.age; do ~/kit/age -d -i ~/kit/identity.txt "$f" > "${f%.age}"; done
   grep -l "name-of-the-file" manifests/*.json     # the file name is the bundle id
   ```
2. **Ask for the temporary copy** (Bulk, the cheapest, valid for 7 days)
   ```bash
   aws s3api restore-object --bucket backup-tool-archive-<id> \
     --key archive/<job>/bundles/<bundle>.tar.age \
     --restore-request '{"Days":7,"GlacierJobParameters":{"Tier":"Bulk"}}' --profile backup-tool
   ```
3. **Check** after a few hours: it is ready when `Restore` says `ongoing-request="false"`
   ```bash
   aws s3api head-object --bucket backup-tool-archive-<id> \
     --key archive/<job>/bundles/<bundle>.tar.age --profile backup-tool
   ```
4. **Download and decrypt**
   ```bash
   aws s3 cp s3://backup-tool-archive-<id>/archive/<job>/bundles/<bundle>.tar.age . --profile backup-tool
   ~/kit/age -d -i ~/kit/identity.txt <bundle>.tar.age | tar -xf - -C ~/Restore
   ```

Files come back with their original path under `~/Restore` (for example
`~/Restore/Volumes/VIDEO/…`).

### Monthly history (full copies, Deep Archive)

One full, compressed copy per month of every Active and Critical job:
`history/monthly/<job>/` for the last 12 months, `history/yearly/<job>/` for December's,
kept for ever. As for the archive, first ask for the temporary copy:

```bash
aws s3 ls s3://backup-tool-archive-<id>/history/monthly/<job>/ --profile backup-tool   # or history/yearly
aws s3api restore-object --bucket backup-tool-archive-<id> \
  --key history/monthly/<job>/<date>.tgz.age \
  --restore-request '{"Days":7,"GlacierJobParameters":{"Tier":"Bulk"}}' --profile backup-tool
# after 12–48 hours, when head-object says ongoing-request="false":
aws s3 cp s3://backup-tool-archive-<id>/history/monthly/<job>/<date>.tgz.age . --profile backup-tool
~/kit/age -d -i ~/kit/identity.txt <date>.tgz.age | tar -xzf - -C ~/Restore
```

### At the end

```bash
rm -P ~/kit/identity.txt
```

## If the backups were deleted or encrypted on S3

For when the Mac's AWS credentials were stolen, or ransomware reached the buckets. Nothing is
lost at once: a delete only hides an object and an overwrite leaves the old version below the
new one. **There is a deadline**: old versions stay 90 days in the restic bucket and 30 days
in the critico one. In the archive bucket the Mac cannot delete, but it can overwrite: the old
version stays below, kept by the Object Lock for 180 days from its upload, and for the monthly
history 30 days more. The watchdog counts deletes, not overwrites.

1. **Stop the access first.** AWS console → IAM Roles Anywhere → *Trust anchors* → disable.
   Credentials already given out last up to 12 hours more: IAM → role `backup-tool-mac` →
   *Revoke active sessions*. Then stop the Mac's backups (`bt agent uninstall`)
2. **Find out when it started**: the last good backup in the Slack channel or in the history
3. **Look, then bring back** (times are UTC, from a checkout of the repository, with the SSO
   login and never with the Mac's certificate; it needs `aws` and `jq`):
   ```bash
   aws sso login --profile backup-tool
   scripts/undelete.sh --dry-run --since 2026-01-31T03:00:00 backup-tool-restic-<id> restic/<job>/
   scripts/undelete.sh --since 2026-01-31T03:00:00 backup-tool-restic-<id> restic/<job>/
   # only if objects were overwritten too:
   scripts/undelete.sh --restore-overwritten 2026-01-31T03:00:00 backup-tool-restic-<id> restic/<job>/
   ```
   The same for `backup-tool-critico-<id>` and `critico/<job>/`. Always give `--since`:
   restic and the retention delete on purpose every night. Objects over 5 GB that were
   overwritten are not copied by the script: in the console, delete the newer version.
   In the **archive bucket** (Deep Archive, Object Lock) the script cannot copy either: list the
   versions, then delete the newer one, which needs the SSO administrator login:
   ```bash
   aws s3api list-object-versions --bucket backup-tool-archive-<id> --prefix <key> --profile backup-tool
   aws s3api delete-object --bucket backup-tool-archive-<id> --key <key> --version-id <newer one> \
     --bypass-governance-retention --profile backup-tool
   ```
   This works with the lock in GOVERNANCE mode; in COMPLIANCE mode nobody can delete before the
   lock ends, and the old version is read with its version id (`--version-id` of `get-object`)
4. **Check**: `restic check` on every repository (Way B, *Active*), then a test restore
5. Only then a new certificate for the Mac, and the trust anchor enabled again

Without the repository: in the S3 console turn on *Show versions* and delete the *Delete
marker* rows.

## If the backup account is gone

⚠️ **This works only if you set up the optional vault** (`infra/vault`, a second AWS account) **and
verified the first copy.** Without them there is no second copy.

For when the `backup-tool` account is closed, suspended or taken over. The vault account holds a
second copy (`infra/vault`) that nobody can delete before its lock ends, not even its
administrators: **90 days** from the arrival for the daily backups, 180 for the Archive.

| Bucket in the vault | What is in it | How it gets there |
|---|---|---|
| `backup-vault-restic-<vault>` | Active, as in the original | By itself, within minutes |
| `backup-vault-critico-<vault>` | Critical, as in the original | By itself, within minutes |
| `backup-vault-archive-<vault>` | **Only the chosen Archive jobs**, the yearly history, the kit | By hand (`scripts/copy-to-vault.py`) |

⚠️ **The limit of this copy**: both accounts are in one AWS Organization with one payer. If the
whole organisation is closed, suspended for an unpaid bill, or its management account is taken
over, both copies are at risk. After the lock ends, an administrator of the vault can delete too.

1. **Access**: `aws configure sso` for the vault account, profile `backup-vault`, region
   `eu-central-1`, then `aws sso login --profile backup-vault`
2. **Programs**: `recovery-kit/` in `backup-vault-archive-<vault>`, as in Way B
3. **Were the backups deleted first?** Deletes reach the vault too, as markers that hide an
   object; the version below stays 90 days. If the snapshots look wrong, bring them back there:
   ```bash
   AWS_PROFILE=backup-vault scripts/undelete.sh --dry-run --since 2026-01-31T03:00:00 backup-vault-restic-<vault> restic/<job>/
   ```
4. **Active**: as in Way B, with the other bucket and without writing a lock:
   ```bash
   eval "$(aws configure export-credentials --profile backup-vault --format env)"
   export RESTIC_REPOSITORY="s3:https://s3.eu-central-1.amazonaws.com/backup-vault-restic-<vault>/restic/<job>"
   ~/kit/restic --no-lock snapshots
   ~/kit/restic --no-lock restore latest --target ~/Restore
   ```
5. **Critical**: as in Way B, from `backup-vault-critico-<vault>` with `--profile backup-vault`
6. **Archive and yearly history**: as in Way B (temporary copy, up to 48 hours), from
   `backup-vault-archive-<vault>` with `--profile backup-vault`

The daily copies are in Glacier Instant Retrieval: readable at once, 0.03 $/GB to read.

**Test it** after the first copy and once a year, on a small job: steps 1, 2 and 4 on the smallest
Active job, 5 on a Critical one, 6 on the smallest bundle of one Archive job. Compare the files
with the originals. A copy never restored is not a copy yet.

### The vault copy is late

The watchdog says that objects are not in the vault after some days:

- **restic or critico**: the replication fails. `aws s3api head-object` on a recent object of the
  original says `"ReplicationStatus": "FAILED"`. Look at the role `backup-vault-replication` and at
  the policy of the vault bucket (`terraform plan` in `infra/vault`). Failed objects are not tried
  again: when it is fixed, `scripts/copy-to-vault.py daily --apply` copies them
- **archive**: run `scripts/copy-to-vault.py archive`, then with `--apply`, twice within the days
  it says (Deep Archive needs up to 48 hours in between)

## Restore costs

- The first **100 GB a month** downloaded from AWS are free, then about 0.09 $/GB
- From the Archive, also about 0.005 $/GB for the temporary copy (Bulk)
- A 1 TB archive at once, for example: about 88 $. In 100 GB slices a month: about 5 $

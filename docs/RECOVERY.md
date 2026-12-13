# Emergency restore — Strata (BackupTool)

This file is in three places: in the repository (`docs/RECOVERY.md`), inside the app, and on
S3 in the `recovery-kit/` folder of the archive bucket, together with the `restic`, `age` and
`age-keygen` programs. It is for when the Mac is gone, or when BackupTool does not work and
the data must be recovered anyway.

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

1. **Tools**: `xcode-select --install`, then `brew install restic age awscli`
2. **Code**: `git clone` your copy of the repository. If it is not available, recover the
   project folder from the backup with Way B, if a backup holds it
3. **Build**:
   ```bash
   cd strata
   scripts/build-app.sh
   cp -R .build/app/BackupTool.app /Applications/
   alias bt=/Applications/BackupTool.app/Contents/MacOS/backuptool
   ```
4. **Put the keys back** (do not create new ones: the backups would become unreadable):
   `bt keys import`, then paste the age key and the restic password
5. **Configuration**: `bt config init`. If you recovered `infra/.env.local`, run
   `source infra/.env.local` first: account and ARNs go into the file. Otherwise, in
   `~/Library/Application Support/BackupTool/config.json` replace `000000000000` with the
   account id. To restore, SSO access is enough: in every S3 destination put
   ```json
   "credentialProcess": ["/opt/homebrew/bin/aws", "configure", "export-credentials",
                         "--profile", "backup-tool", "--format", "process"]
   ```
   and before every session run `aws sso login --profile backup-tool`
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
   `credentialProcess` goes back to `aws_signing_helper`. Then `bt agent install` and *Full
   Disk Access* for BackupTool in System Settings

## Way B — without BackupTool

### Get the programs

Download `restic`, `age`, `age-keygen` (Apple silicon) from `recovery-kit/`, or install
them with `brew install restic age`.

```bash
mkdir ~/kit && cd ~/kit
aws s3 cp s3://backup-tool-archive-<id>/recovery-kit/ . --recursive --profile backup-tool
chmod +x restic age age-keygen
xattr -d com.apple.quarantine restic age age-keygen 2>/dev/null   # if downloaded with a browser
```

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

## Restore costs

- The first **100 GB a month** downloaded from AWS are free, then about 0.09 $/GB
- From the Archive, also about 0.005 $/GB for the temporary copy (Bulk)
- A 1 TB archive at once, for example: about 88 $. In 100 GB slices a month: about 5 $

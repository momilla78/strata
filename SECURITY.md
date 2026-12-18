# Security

Strata handles encryption keys and backups of personal data, so security reports are welcome.

## Reporting a vulnerability

Please **do not open a public issue**. Use GitHub's private reporting instead: the
*Security* tab of this repository → *Report a vulnerability*. Describe what you found and
how to reproduce it. This is a personal project: there is no guaranteed response time, but
reports are read.

## What is in scope

- Anything that could expose backup content, keys or credentials
- Anything that could make a backup silently incomplete, or a restore write over original files
- The Terraform in `infra/` granting more than the client policy intends

## Design notes

- Data is encrypted on the Mac (restic, age) before it is uploaded; AWS sees only ciphertext
- The age private key (Critical and Archive backups) is not stored on the Mac: a restore asks for
  it and keeps it in memory only
- No long-lived AWS keys: temporary credentials through IAM Roles Anywhere. The Mac's private key
  cannot be copied out of the Keychain, but any process running as you can *use* it through
  Amazon's `aws_signing_helper`, and get the same temporary credentials
- The app has Full Disk Access, so what it copies, where, and with which programs is approved by an
  administrator. The approved configuration and restic, age and `aws_signing_helper` (pinned
  checksums) are in a folder owned by root. No job starts if `config.json` differs from the approved
  copy, and owner, signature and code hash of a program are checked before every launch
- The app has the hardened runtime and takes neither its data folder nor its programs from the
  environment. It does not protect from code that is already root, or from approving a change that
  is not yours
- The Mac's role cannot delete in the Archive bucket, which has Object Lock, but it can overwrite:
  the old version stays below. The recovery kit there holds the official downloads of restic and
  age, and the emergency restore checks their SHA-256 against a copy kept outside AWS before
  running them
- macOS gives Full Disk Access to the program that launchd starts, and any process running as you
  can ask launchd to start it. Started that way, the command line accepts only the backups
  (`run-due`, `run <job>`), which copy what the approved configuration says: not listing,
  searching or restoring files
- The release app is built only from a commit with no uncommitted changes on which the whole test
  suite passed
- Notifications never contain file names, paths, mail subjects or contacts

## Known risk: the Active backups

The nightly run needs the restic password with nobody there, so it is in the login Keychain, where
any process running as you can read it. With it, and the AWS credentials above, malicious code
running as you can read every version kept in your **Active** backups: typically mail, documents,
projects (with their `.env` files) and the history of AI assistants, files already deleted from
the Mac included. It cannot read Critical and Archive backups. It is declared, not fixed: a
confirmation in the app would be easy to go around.

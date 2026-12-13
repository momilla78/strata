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
- No long-lived AWS keys: temporary credentials through IAM Roles Anywhere, with the Mac's
  private key non-exportable in the Keychain
- The Mac's role cannot delete in the Archive bucket, which has Object Lock
- Notifications never contain file names, paths, mail subjects or contacts

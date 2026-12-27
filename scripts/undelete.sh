#!/usr/bin/env bash
# Brings back backups deleted or overwritten on S3 (stolen credentials, ransomware, a
# mistake). The buckets keep old versions for a while (infra/buckets.tf: 90 days on restic,
# 30 on critico): until then a delete only hides an object behind a "delete marker", and an
# overwrite leaves the old version below the new one.
#
#   scripts/undelete.sh [options] <bucket> <prefix>
#
#   --since TIME                only what was deleted from TIME on (UTC, 2026-01-31T03:00:00).
#                               Use it: restic and the retention delete on purpose every night
#   --restore-overwritten TIME  instead: every object overwritten from TIME on goes back to
#                               its last version before TIME (a copy; nothing is removed)
#   --dry-run                   only list what would be done
#
# First the deletes, then the overwrites. restic's locks/ are always left out: they come and
# go at every run, and old ones brought back would block the repository.
#
# It runs with your SSO login (AWS_PROFILE, default backup-tool), never with the Mac's role:
# that one is the role to distrust, and it cannot remove versions. Needs aws and jq.
set -euo pipefail

export AWS_PROFILE="${AWS_PROFILE:-backup-tool}"
fail() { echo "undelete: $*" >&2; exit 1; }
is_time() { [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]; }

since="" before="" dry_run=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) dry_run=1; shift ;;
    --since) since="${2:-}"; is_time "$since" || fail "--since wants a UTC time like 2026-01-31T03:00:00"; shift 2 ;;
    --restore-overwritten) before="${2:-}"; is_time "$before" || fail "--restore-overwritten wants a UTC time like 2026-01-31T03:00:00"; shift 2 ;;
    -*) fail "unknown option $1" ;;
    *) break ;;
  esac
done
[[ $# -eq 2 && -n "$1" && -n "$2" ]] || fail "usage: scripts/undelete.sh [--dry-run] [--since TIME | --restore-overwritten TIME] <bucket> <prefix>"
[[ -z "$since" || -z "$before" ]] || fail "--since and --restore-overwritten are two separate runs"
bucket="$1" prefix="$2"
command -v jq >/dev/null || fail "jq is missing: brew install jq"

caller="$(aws sts get-caller-identity --query Arn --output text)" || fail "no AWS access: aws sso login --profile $AWS_PROFILE"
[[ "$caller" == *:assumed-role/AWSReservedSSO_* ]] || fail "this is not an SSO login: it must not run with the Mac's role or an access key"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
echo "Reading the versions in s3://$bucket/$prefix …"
aws s3api list-object-versions --bucket "$bucket" --prefix "$prefix" --output json > "$work/versions.json"
[[ -s "$work/versions.json" ]] || echo '{}' > "$work/versions.json"

if [[ -z "$before" ]]; then
  # The current version is a delete marker: removing the marker shows the object again.
  # Two deletes in a row leave two markers: every one above the newest real version goes.
  jq --arg since "$since" '
      (reduce (.Versions // [])[] as $v ({}; .[$v.Key] = ([.[$v.Key] // "", $v.LastModified] | max))) as $newest
      | [.DeleteMarkers // [] | group_by(.Key)[] | select(any(.[]; .IsLatest)) | .[]
      | select(.LastModified >= ($newest[.Key] // ""))
      | select((.Key | contains("/locks/") | not) and .LastModified[0:19] >= $since)
      | {Key, VersionId, LastModified}]' "$work/versions.json" > "$work/todo.json"
  what="delete markers to remove"
else
  # The current version is from TIME or later: the newest one before TIME goes back on top.
  jq --arg before "$before" '[.Versions // [] | group_by(.Key)[]
      | select(any(.[]; .IsLatest and .LastModified[0:19] >= $before))
      | map(select(.LastModified[0:19] < $before)) | select(length > 0) | max_by(.LastModified)
      | select(.Key | contains("/locks/") | not)
      | {Key, VersionId, LastModified}]' "$work/versions.json" > "$work/todo.json"
  what="overwritten objects to restore"
fi

total="$(jq length "$work/todo.json")"
echo "$total $what"
jq -r '.[] | "  \(.LastModified[0:19])  \(.Key)"' "$work/todo.json" > "$work/list.txt"
if [[ -n "$dry_run" ]]; then cat "$work/list.txt"; exit 0; fi
[[ "$total" -gt 0 ]] || exit 0
head -20 "$work/list.txt"
[[ "$total" -le 20 ]] || echo "  … (--dry-run lists them all)"
read -r -p "Type yes to go on: " answer
[[ "$answer" == yes ]] || fail "stopped, nothing was changed"

if [[ -z "$before" ]]; then
  for ((start = 0; start < total; start += 1000)); do
    jq --argjson start "$start" '{Quiet: true, Objects: [.[$start:$start + 1000][] | {Key, VersionId}]}' \
      "$work/todo.json" > "$work/batch.json"
    aws s3api delete-objects --bucket "$bucket" --delete "file://$work/batch.json" --output json > "$work/result.json"
    if [[ -s "$work/result.json" ]] && jq -e '(.Errors // []) | length > 0' "$work/result.json" >/dev/null; then
      jq -r '.Errors[] | "  \(.Code)  \(.Key)"' "$work/result.json" >&2
      fail "some delete markers were not removed"
    fi
  done
else
  # A single copy goes up to 5 GB: a bigger object stops here with AWS's message.
  jq -r --arg bucket "$bucket" '.[] | [.Key, "\($bucket)/\(.Key | split("/") | map(@uri) | join("/"))?versionId=\(.VersionId)"] | @tsv' \
    "$work/todo.json" > "$work/copies.tsv"
  while IFS=$'\t' read -r key source; do
    aws s3api copy-object --bucket "$bucket" --key "$key" --copy-source "$source" --output json > /dev/null < /dev/null
  done < "$work/copies.tsv"
fi
echo "Done: $total $what. Now check the backups (restic check, or a test restore)."

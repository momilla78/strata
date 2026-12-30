#!/usr/bin/env bash
# Public-copy check: personal data and credentials must never reach a public repository.
#
# Runs in the CI of every public copy (as scripts/check-public.sh) and from the local
# pre-push hook installed by the guard's install.sh. It checks
# every commit given, not only the last one: a value added and then removed is still in
# the history that gets published.
#
# It prints commit, file, line and category, NEVER the matched text: the CI log of a
# public repository is public too. Set PUBLIC_CHECK_VERBOSE=1 (the local hook does) to
# also see file names that themselves match the denylist.
#
# Usage: scripts/check-public.sh [<git rev-list arguments>]   (default: HEAD, whole history)
#
# Checks:
#   patterns, always: AWS account ids (12 digits, not inside a hex digest), email addresses, macOS and Linux home
#     paths, Slack webhook URLs, AWS access keys, GitHub and Slack tokens, CloudFront
#     hosts, private keys (a line that is exactly a PEM header, or an age identity);
#     obvious placeholders (name@, /Users/m, /home/runner) are skipped. Commit author
#     and committer must use a noreply address, and their names must be one of the
#     public handles below or stay clear of the denylist.
#   denylist, when given: PUBLIC_DENYLIST_FILE (a file) or PUBLIC_DENYLIST (its content,
#     as a CI secret). One term per line, whole word, case-insensitive; blank lines and
#     lines starting with # are ignored. Checked in file contents, file names and
#     commit messages.
#   exceptions: .public-allow in the repository root, one exact matched string per
#     line, for placeholders that look real. Never put a real value there.
set -euo pipefail
# Bytes, not characters: in a UTF-8 locale grep skips, without a word, a line that is not valid
# UTF-8, and a compiled file is made of those.
export LC_ALL=C

if [[ $# -gt 0 ]]; then revs=("$@"); else revs=(HEAD); fi
commits="$(git rev-list "${revs[@]}")"
if [[ -z "$commits" ]]; then
  echo "check-public: no commits to check"
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
hits="$work/hits"
: > "$hits"

# Placeholders that are safe by construction (AWS documentation examples, demo ids).
builtin_allow='111122223333
444455556666
123456789012
000000000000
AKIAIOSFODNN7EXAMPLE'
# Commit author and committer names that are public by choice. Checked before the
# denylist, which may hold them: published history is never rewritten, so a handle
# already in it must never start failing the check.
public_names='momilla78
momillalab
GitHub
dependabot[bot]
github-actions[bot]'
allow="$work/allow"
{
  echo "$builtin_allow"
  if [[ -f .public-allow ]]; then grep -v -e '^#' -e '^$' .public-allow || true; fi
} > "$allow"

deny="$work/deny"
if [[ -n "${PUBLIC_DENYLIST_FILE:-}" ]]; then
  [[ -f "$PUBLIC_DENYLIST_FILE" ]] || { echo "check-public: $PUBLIC_DENYLIST_FILE not found" >&2; exit 2; }
  grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$PUBLIC_DENYLIST_FILE" > "$deny" || true
elif [[ -n "${PUBLIC_DENYLIST:-}" ]]; then
  printf '%s\n' "$PUBLIC_DENYLIST" | grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' > "$deny" || true
else
  : > "$deny"
fi
# grep -w takes "_" as part of a word, so it does not see a term inside term_x. Here a
# word ends at anything that is not a letter or a digit. A term that has a "_" itself is
# a project name: there "_" still counts, or My_App would match MY_APP_ROLE.
# In the C locale -i folds only ASCII letters: a term with accents goes in as written, in
# lower and in upper case.
deny_re="$work/deny_re"
perl -CSD -ne 'chomp; my %seen; print map { "$_\n" } grep { !$seen{$_}++ }
  (/[^\x00-\x7F]/ ? ($_, lc, uc, ucfirst lc) : $_)' "$deny" > "$deny.forms"
sed -e 's/[][\\.^$*+?(){}|]/\\&/g' \
  -e '/_/s/^.*$/(^|[^[:alnum:]_])&([^[:alnum:]_]|$)/' \
  -e '/_/!s/^.*$/(^|[^[:alnum:]])&([^[:alnum:]]|$)/' "$deny.forms" > "$deny_re"
if [[ -s "$deny" ]]; then
  echo "check-public: $(wc -l < "$deny" | tr -d ' ') denylist terms, $(echo "$commits" | wc -l | tr -d ' ') commits"
else
  echo "check-public: no denylist given, pattern checks only ($(echo "$commits" | wc -l | tr -d ' ') commits)"
fi

# A file path is shown unless it matches the denylist and we are not verbose.
show_path() {
  if [[ -s "$deny" && "${PUBLIC_CHECK_VERBOSE:-}" != 1 ]] && grep -q -i -E -f "$deny_re" <<< "$1"; then
    echo "[path withheld: it matches the denylist]"
  else
    echo "$1"
  fi
}

# category|extended regex. The match is filtered by keep() below, then dropped.
patterns='aws-account-id|[0-9A-Za-z]*[0-9]{12,}[0-9A-Za-z]*
email|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}
home-path|/Users/[A-Za-z0-9._-]+
linux-home|(^|[[:space:]=:(`"'\''])/home/[A-Za-z0-9._-]+
slack-webhook|hooks\.slack\.com/services/T[A-Za-z0-9]{6,}
slack-token|xox[abpors]-[A-Za-z0-9-]{10,}
github-token|(ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{40,}
cloudfront-host|[a-z0-9]{13,14}\.cloudfront\.net
aws-access-key|(AKIA|ASIA)[0-9A-Z]{16}
private-key|^-----BEGIN [A-Z ]*PRIVATE KEY-----[[:space:]]*$|AGE-SECRET-KEY-1[0-9A-Z]{10,}'

# Exit 0 when a matched string is a real hit for its category.
keep() {
  local category="$1" match="$2"
  grep -q -x -F -e "$match" "$allow" && return 1
  case "$category" in
    aws-account-id)
      # The match is a whole alphanumeric word, so ids next to each other are all seen.
      # A hex digest (a pip --hash, a git SHA) is not an id, whatever digits it holds.
      [[ ${#match} -ge 32 && "$match" =~ ^[0-9a-fA-F]+$ && "$match" =~ [a-fA-F] ]] && return 1
      local run
      for run in ${match//[!0-9]/ }; do [[ ${#run} -eq 12 ]] && return 0; done
      return 1 ;;
    email)
      local user="${match%%@*}" domain
      domain="$(printf '%s' "${match#*@}" | tr '[:upper:]' '[:lower:]')"
      case "$domain" in
        example.com|example.org|example.net|*.example|*.example.com|users.noreply.github.com) return 1 ;;
        *.png|*.jpg|*.jpeg|*.svg|*.webp|*.gif) return 1 ;;   # icon@2x.png
      esac
      case "$user" in noreply|no-reply|name|user|you|your.name|someone|firstname.lastname) return 1 ;; esac
      [[ "$match" != "git@github.com" ]] ;;
    home-path)
      local name="${match#/Users/}"
      [[ ${#name} -le 2 ]] && return 1   # /Users/m in a test fixture
      case "$name" in Shared|you|example|USER|username|runner) return 1 ;; esac ;;
    linux-home)   # not after a host: console.example.com/home/dashboard is a URL
      local name="${match#*/home/}"
      [[ ${#name} -le 2 ]] && return 1
      case "$name" in runner|user|you|example|username|ubuntu|USER) return 1 ;; esac ;;
    *) return 0 ;;
  esac
}

while IFS= read -r commit; do
  short="${commit:0:7}"
  # Contents: commit:file:line:match, one line per match (-o).
  while IFS='|' read -r category regex; do
    # Binary files hold home paths (compiled code); the other patterns would match noise there.
    [[ "$category" == home-path ]] && binary=-a || binary=-I
    git grep -o -n "$binary" -E -e "$regex" "$commit" -- . ':!.public-allow' 2>/dev/null |
      while IFS= read -r line; do
        rest="${line#*:}"; file="${rest%%:*}"; rest="${rest#*:}"; num="${rest%%:*}"; match="${rest#*:}"
        if keep "$category" "$match"; then
          printf '%s\t%s:%s\t%s\n' "$short" "$(show_path "$file")" "$num" "$category" >> "$hits"
        fi
      done || true
  done <<< "$patterns"
  if [[ -s "$deny" ]]; then
    git grep -n -a -i -E -f "$deny_re" "$commit" -- . ':!.public-allow' 2>/dev/null |
      while IFS= read -r line; do
        rest="${line#*:}"; file="${rest%%:*}"; rest="${rest#*:}"; num="${rest%%:*}"
        printf '%s\t%s:%s\t%s\n' "$short" "$(show_path "$file")" "$num" "denylist" >> "$hits"
      done || true
    git ls-tree -r --name-only "$commit" | grep -i -E -f "$deny_re" |
      while IFS= read -r file; do
        printf '%s\t%s\t%s\n' "$short" "$(show_path "$file")" "denylist-in-file-name" >> "$hits"
      done || true
  fi
  # Commit metadata: noreply addresses only, nothing personal in the message.
  for email in "$(git log -1 --format=%ae "$commit")" "$(git log -1 --format=%ce "$commit")"; do
    case "$email" in
      *@users.noreply.github.com|noreply@github.com) ;;
      *) printf '%s\t(commit metadata)\t%s\n' "$short" "author-or-committer-email" >> "$hits" ;;
    esac
  done
  for name in "$(git log -1 --format=%an "$commit")" "$(git log -1 --format=%cn "$commit")"; do
    # Here-strings, not pipes: under pipefail `printf | grep -q` can fail on SIGPIPE
    # when grep exits early, and a match would be read as no match.
    grep -q -x -F -e "$name" <<< "$public_names" && continue
    if [[ -s "$deny" ]] && grep -q -i -E -f "$deny_re" <<< "$name"; then
      printf '%s\t(commit metadata)\t%s\n' "$short" "author-or-committer-name" >> "$hits"
    fi
  done
  # Dependabot signs every commit with GitHub's public bot address: that exact line, and
  # only that line, is not personal data. Any other address in the message still counts.
  message="$(git log -1 --format=%B "$commit" |
    sed '/^Signed-off-by: dependabot\[bot\] <support@github\.com>$/d')"
  while IFS='|' read -r category regex; do
    printf '%s\n' "$message" | grep -o -E -e "$regex" 2>/dev/null |
      while IFS= read -r match; do
        keep "$category" "$match" && printf '%s\t(commit message)\t%s\n' "$short" "$category" >> "$hits"
      done || true
  done <<< "$patterns"
  if [[ -s "$deny" ]] && grep -q -i -E -f "$deny_re" <<< "$message"; then
    printf '%s\t(commit message)\t%s\n' "$short" "denylist" >> "$hits"
  fi
done <<< "$commits"

if [[ -s "$hits" ]]; then
  # The same line found in many commits is reported once, with the newest commit.
  echo "check-public: personal data or credentials found (matched text not shown):" >&2
  awk -F'\t' '!seen[$2 FS $3]++' "$hits" | sed 's/^/  /' >&2
  echo "Remove them, rewrite the commits that hold them, or list a placeholder in .public-allow." >&2
  exit 1
fi
echo "check-public: clean"

#!/usr/bin/env bash
# Fails if any source file is excluded by .gitignore.
#
# .gitignore carries deliberately blunt patterns for sensitive files — *secret*, *password*,
# *.key, .env* — and they match on the name alone, anywhere in the tree, folders included.
# git add skips such a file without a word, so code can be "committed" without ever reaching
# the repository. It happened three times in another project; this check is what notices.
#
# Generic: only the list of source folders is specific to this project.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Only the folders that exist: the public copy (Strata) has no .claude/.
roots=()
for path in Sources Tests scripts infra docs Support .claude .github Package.swift; do
  [[ -e "$path" ]] && roots+=("$path")
done

offenders=$(
  find "${roots[@]}" \
    \( -name '*.swift' -o -name '*.sh' -o -name '*.tf' -o -name '*.plist' \
       -o -name '*.py' -o -name '*.json' -o -name '*.yml' -o -name '*.hcl' \) \
    -not -path '*/.terraform/*' -not -path '*/.build/*' 2>/dev/null \
  | sort \
  | while IFS= read -r file; do
      if git check-ignore -q "$file" 2>/dev/null; then
        printf '  %s   matched by: %s\n' "$file" "$(git check-ignore -v "$file" | cut -f1)"
      fi
    done
)

if [ -n "$offenders" ]; then
  echo "These source files are excluded by .gitignore and would never reach the repository:" >&2
  echo >&2
  echo "$offenders" >&2
  echo >&2
  echo "Rename them. Do not add a .gitignore exception: the sensitive-file patterns stay blunt" >&2
  echo "on purpose, and an exception is how one of them quietly stops protecting something." >&2
  echo >&2
  echo 'Avoid "secret", "password" and "key" in any file OR DIRECTORY name; use "credential".' >&2
  exit 1
fi

# The opposite mistake, the one CI can see: a file .gitignore excludes, forced in with git add -f.
forced=$(git ls-files -ci --exclude-standard)
if [ -n "$forced" ]; then
  printf 'Tracked although .gitignore excludes them:\n%s\n' "$forced" >&2
  exit 1
fi

echo "No source file is gitignored."

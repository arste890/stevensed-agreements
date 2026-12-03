#!/bin/sh
# Refresh the vendored Policy Library field maps from a Policy Library commit (default: origin/main).
# Usage: spec/fixtures/stevensed/policy-library/refresh.sh [path to Policy-Library] [commit]
# Copies every current and upcoming map identity hears about (FRM-101, 103, 105, 108 and 301, and the First-Time
# Enrollment and Annual Renewal packets; archived versions are left out), unchanged, and records the commit.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=${1:-../Policy-Library}
commit=$(git -C "$repo" rev-parse "${2:-origin/main}")
find "$here" -name '*.json' -delete
git -C "$repo" ls-tree --name-only "$commit" forms/docuseal/ forms/docuseal/envelopes/ |
  grep -E '\.json$' | grep -E 'FRM-(101|103|105|108|301)|envelopes/(First|Annual)' |
  while read -r f; do git -C "$repo" show "$commit:$f" > "$here/$(basename "$f")"; done
sed -i.bak "s/^- Commit: .*/- Commit: \`$commit\`/; s/^- Copied: .*/- Copied: $(date +%F)/" "$here/SOURCE.md"
rm -f "$here/SOURCE.md.bak"
echo "Copied $(ls "$here"/*.json | wc -l | tr -d ' ') maps from $commit"

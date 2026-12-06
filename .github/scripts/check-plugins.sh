#!/bin/bash
# Repo-level consistency checks that `claude plugin validate` does not cover:
#   1. every plugins/<name>/ is registered in marketplace.json and vice versa
#   2. name / version / description / author agree between plugin.json and
#      its marketplace.json entry (`claude plugin tag` refuses otherwise)
#   3. every tracked *.sh is recorded by git as mode 100755
# Run from the repository root: .github/scripts/check-plugins.sh
set -uo pipefail

MARKETPLACE=.claude-plugin/marketplace.json
fail=0
err() { echo "::error${2:+ file=$2}::$1"; fail=1; }

# 1. registration, both directions
for dir in plugins/*/; do
  name=$(basename "$dir")
  jq -e --arg n "$name" '.plugins[] | select(.name == $n)' "$MARKETPLACE" >/dev/null \
    || err "plugins/$name is not registered in $MARKETPLACE" "$MARKETPLACE"
done
while IFS=$'\t' read -r name source; do
  [ "$source" = "./plugins/$name" ] \
    || err "marketplace entry '$name' has source '$source', expected './plugins/$name'" "$MARKETPLACE"
  [ -f "plugins/$name/.claude-plugin/plugin.json" ] \
    || err "marketplace entry '$name' has no plugins/$name/.claude-plugin/plugin.json" "$MARKETPLACE"
done < <(jq -r '.plugins[] | [.name, .source] | @tsv' "$MARKETPLACE")

# 2. duplicated fields stay in sync
for manifest in plugins/*/.claude-plugin/plugin.json; do
  name=$(jq -r .name "$manifest")
  entry=$(jq -c --arg n "$name" '.plugins[] | select(.name == $n)' "$MARKETPLACE")
  [ -n "$entry" ] || continue   # already reported above
  for field in name version description author; do
    a=$(jq -cS ".$field" "$manifest")
    b=$(jq -cS ".$field" <<<"$entry")
    [ "$a" = "$b" ] \
      || err "$name: '$field' differs: plugin.json $a vs marketplace.json $b" "$manifest"
  done
done

# 3. shell scripts are executable in git
while read -r mode _ _ path; do
  [ "$mode" = 100755 ] || err "$path is mode $mode in git, expected 100755 (git update-index --chmod=+x)" "$path"
done < <(git ls-files -s -- '*.sh')

[ "$fail" = 0 ] && echo "All plugin consistency checks passed."
exit "$fail"

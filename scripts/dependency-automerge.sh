#!/usr/bin/env bash
# Approves a Dependabot or Renovate pull request and turns on GitHub's auto-merge (squash) for it, but only when it
# is safe to merge without a person looking at it. GitHub then merges it once the required status checks pass; the
# approval is tied to the head commit, so a later push (which dismisses stale approvals) needs a new run.
#
# Safe means ALL of:
#   1. opened by dependabot[bot] or renovate[bot], from a branch in this repository, open and not a draft;
#   2. every commit is authored by that bot (a commit by anyone else, even the owner, stops it);
#   3. only dependency manifests, lockfiles, workflow/action files and Dockerfiles changed;
#   4. every update in the pull request is a patch or minor version update (a 0.x minor counts as major), read from
#      Dependabot's "Updates `x` from A to B" / "Bumps [x](...) from A to B" lines or Renovate's
#      "`A` → `B`" table cells. Anything that can't be read (digests, ranges, pre-releases, lock file maintenance,
#      a group whose updates don't all show up) is left for a person.
# How old a release must be is not checked here: that is Dependabot's `cooldown` and Renovate's `minimumReleaseAge`.
#
# Not safe is not an error: the job passes with a notice saying why. A safe pull request that can't be approved or
# set to auto-merge IS an error (usually a repository setting, see the message).
# Env: GH_TOKEN (github.token with contents: write, pull-requests: write), GITHUB_REPOSITORY, PR_NUMBER.
set -euo pipefail

summary() { echo "$1" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; }
skip() {
  echo "::notice::Not auto-merging #$PR_NUMBER: $1. Left for a person."
  summary "- Dependency auto-merge: #$PR_NUMBER left for a person ($1)"
  exit 0
}

if [[ ! ${PR_NUMBER:-} =~ ^[1-9][0-9]*$ ]]; then
  echo "::error::No pull request number (run this from a pull_request workflow)."
  exit 1
fi
repo="$GITHUB_REPOSITORY"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

gh api "repos/$repo/pulls/$PR_NUMBER" > "$work/pr.json"
author="$(jq -r '.user.login' "$work/pr.json")"
head_sha="$(jq -r '.head.sha' "$work/pr.json")"

# 1. Author, origin, state.
case "$author" in
  "dependabot[bot]"|"renovate[bot]") ;;
  *) echo "Pull request #$PR_NUMBER is by $author, not Dependabot or Renovate; nothing to do."; exit 0 ;;
esac
[ "$(jq -r '.user.type' "$work/pr.json")" = "Bot" ] || skip "the author account is not a bot account"
[ "$(jq -r '.head.repo.full_name' "$work/pr.json")" = "$repo" ] || skip "the branch is not in this repository"
[ "$(jq -r '.state' "$work/pr.json")" = "open" ] || skip "it is not open"
[ "$(jq -r '.draft' "$work/pr.json")" = "false" ] || skip "it is a draft"
[[ $head_sha =~ ^[0-9a-f]{40}$ ]] || skip "no head commit"

# 2. Every commit is the bot's. The listing shows up to 100, so a longer pull request is left alone.
n_commits="$(jq -r '.commits' "$work/pr.json")"
[ "$n_commits" -ge 1 ] && [ "$n_commits" -le 100 ] || skip "it has $n_commits commits"
gh api "repos/$repo/pulls/$PR_NUMBER/commits?per_page=100" > "$work/commits.json"
others="$(jq -r --arg a "$author" '[.[] | select((.author.login // "") != $a)] | length' "$work/commits.json")"
[ "$others" = "0" ] || skip "$others commit(s) not authored by $author"
[ "$(jq -r 'length' "$work/commits.json")" = "$n_commits" ] || skip "the commit list is incomplete"

# 3. Only dependency files.
n_files="$(jq -r '.changed_files' "$work/pr.json")"
[ "$n_files" -ge 1 ] && [ "$n_files" -le 100 ] || skip "it changes $n_files files"
gh api "repos/$repo/pulls/$PR_NUMBER/files?per_page=100" > "$work/files.json"
jq -r '.[].filename' "$work/files.json" > "$work/files.txt"
[ "$(wc -l < "$work/files.txt")" -eq "$n_files" ] || skip "the file list is incomplete"
# A renamed file must be a dependency file under its old name too.
jq -r '.[] | .previous_filename // empty' "$work/files.json" >> "$work/files.txt"
dep_files='(^|/)(package\.json|package-lock\.json|npm-shrinkwrap\.json|yarn\.lock|pnpm-lock\.yaml|requirements[^/]*\.(txt|in)|constraints[^/]*\.txt|pyproject\.toml|poetry\.lock|uv\.lock|Pipfile|Pipfile\.lock|setup\.cfg|go\.mod|go\.sum|Cargo\.toml|Cargo\.lock|Gemfile|Gemfile\.lock|composer\.json|composer\.lock|Dockerfile[^/]*|action\.ya?ml)$|^\.github/workflows/[^/]+\.ya?ml$'
if grep -Ev "$dep_files" "$work/files.txt" > "$work/other-files.txt"; then
  skip "it changes files that are not dependency files: $(head -5 "$work/other-files.txt" | paste -sd ' ' -)"
fi

# 4. The updates and their versions, one "old new" pair per line.
jq -r '.body // ""' "$work/pr.json" | tr -d '\r' > "$work/body.md"
if [ "$author" = "dependabot[bot]" ]; then
  # Grouped: "Updates `name` from A to B" at the start of a line (release-note lines are inside <li> and skipped).
  # Single: "Bumps [name](url) from A to B." on the first line.
  # shellcheck disable=SC2016 # the backticks are literal Markdown
  sed -nE 's/^Updates `[^`]+` from ([^ ]+) to ([^ ]+)$/\1 \2/p' "$work/body.md" > "$work/pairs.txt"
  if [ ! -s "$work/pairs.txt" ]; then
    sed -nE '1s/^Bumps \[[^]]+\]\([^)]*\) from ([^ ]+) to ([^ ]+)$/\1 \2/p' "$work/body.md" | sed -E 's/\.$//' > "$work/pairs.txt"
  fi
  # A group ("Bumps the x group [in /dir] with N update(s)...") says how many updates it has; every one of them
  # must have been read. A group whose count can't be read is left alone.
  if grep -q '^Bumps the ' "$work/body.md"; then
    expected="$(sed -nE '1s/^Bumps the .* with ([0-9]+) updates?([ :.].*)?$/\1/p' "$work/body.md")"
    [ -n "$expected" ] || skip "the number of updates in the group can't be read"
    [ "$(wc -l < "$work/pairs.txt")" -eq "$expected" ] || skip "read $(wc -l < "$work/pairs.txt") of the group's $expected updates"
  fi
else
  # Renovate: the rows of the table under "This PR contains the following updates:"; each must have a
  # "`A` → `B`" (or ->) change cell.
  awk '/^This PR contains the following updates:/ {t = 1; next} t && /^\|/ {print; s = 1; next} t && s {exit}' \
    "$work/body.md" | awk 'NR > 2' > "$work/rows.txt"
  : > "$work/pairs.txt"
  while IFS= read -r row; do
    # shellcheck disable=SC2016 # the backticks are literal Markdown
    pair="$(printf '%s\n' "$row" | sed -nE 's/.*`([^`]+)` (→|->) `([^`]+)`.*/\1 \3/p')"
    [ -n "$pair" ] || skip "an update row has no readable version change"
    echo "$pair" >> "$work/pairs.txt"
  done < "$work/rows.txt"
fi
[ -s "$work/pairs.txt" ] || skip "no version changes could be read from the description"

# Exact versions only: an optional "v" or "==" (a pin), then 1-3 numeric parts. Ranges (^ ~ >= ~=), pre-releases and
# digests are not plain versions and are left for a person. A 0.x minor is a major update.
# Each part has at most 9 digits, so the numeric comparisons below can't overflow.
version() { printf '%s' "$1" | sed -E 's/^(==|v)//' | grep -E '^[0-9]{1,9}(\.[0-9]{1,9}){0,2}$'; }
while read -r old new; do
  o="$(version "$old")" || skip "'$old' is not a plain version"
  n="$(version "$new")" || skip "'$new' is not a plain version"
  IFS=. read -r omaj omin opat <<< "$o"
  IFS=. read -r nmaj nmin npat <<< "$n"
  omin=${omin:-0} opat=${opat:-0} nmin=${nmin:-0} npat=${npat:-0}
  if [ "$nmaj" -ne "$omaj" ]; then skip "$old → $new is a major update"; fi
  if [ "$nmaj" -eq 0 ] && [ "$nmin" -ne "$omin" ]; then skip "$old → $new is a 0.x minor update (treated as major)"; fi
  if [ "$nmin" -lt "$omin" ] || { [ "$nmin" -eq "$omin" ] && [ "$npat" -le "$opat" ]; }; then
    skip "$old → $new is not an upgrade"
  fi
done < "$work/pairs.txt"

# Safe: approve this exact commit, then let GitHub merge it when the required checks pass.
echo "Pull request #$PR_NUMBER is safe to auto-merge ($(wc -l < "$work/pairs.txt") patch/minor update(s), $n_files file(s))."
if ! gh api --method POST "repos/$repo/pulls/$PR_NUMBER/reviews" -f event=APPROVE -f commit_id="$head_sha" \
  -f body="Patch/minor dependency update by $author; approved by the dependency auto-merge workflow." \
  >/dev/null 2>"$work/err"; then
  echo "::error::Could not approve #$PR_NUMBER: $(head -c 300 "$work/err" | tr '\n' ' ')- turn on Settings → Actions → General → \"Allow GitHub Actions to create and approve pull requests\"."
  exit 1
fi
if ! gh pr merge "$PR_NUMBER" --repo "$repo" --auto --squash --match-head-commit "$head_sha" 2>"$work/err"; then
  echo "::error::Approved #$PR_NUMBER but could not turn on auto-merge: $(head -c 300 "$work/err" | tr '\n' ' ')- turn on Settings → General → \"Allow auto-merge\"."
  exit 1
fi
echo "Approved #$PR_NUMBER and turned on auto-merge."
summary "- Dependency auto-merge: approved #$PR_NUMBER and turned on auto-merge"

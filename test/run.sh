#!/usr/bin/env bash
# Tests for the shared scripts, run against test/fixture-module. Each case changes one thing and
# expects the check to fail with a specific message, then restores the fixture.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
fixture="$here/fixture-module"
export ACTION_PATH="$here/../check" GITHUB_REPOSITORY="${GITHUB_REPOSITORY:-dxcufgb/foundry-module-ci}"
export RUNNER_TEMP="${RUNNER_TEMP:-$(mktemp -d)}"
work="$(mktemp -d)"
failures=0

reset() { rm -rf "$work/m"; cp -r "$fixture" "$work/m"; }
run_check() { (cd "$work/m" && bash "$here/../scripts/check.sh") >"$work/out.log" 2>&1; }
expect_pass() {
  if run_check; then echo "ok   $1"; else echo "FAIL $1 (expected success)"; tail -20 "$work/out.log"; failures=$((failures + 1)); fi
}
expect_fail() {
  if run_check; then echo "FAIL $1 (expected failure)"; failures=$((failures + 1));
  elif grep -q -- "$2" "$work/out.log"; then echo "ok   $1";
  else echo "FAIL $1 (failed, but without \"$2\")"; tail -20 "$work/out.log"; failures=$((failures + 1)); fi
}

reset; expect_pass "fixture passes"
reset; run_check
if [ "$(jq -r .version "$work/m/module.json")" = "0.0.0" ] && [ ! -e "$work/m/module.zip" ]; then
  echo "ok   dry run leaves module.json and no zip behind"
else
  echo "FAIL dry run left changes"; failures=$((failures + 1))
fi

reset; mv "$work/m/scripts/main.js" "$work/m/scripts/main.mjs"
jq '.esmodules = ["scripts/main.mjs"]' "$work/m/module.json" > "$work/t" && mv "$work/t" "$work/m/module.json"
expect_pass ".mjs entry points are found and parsed"

reset; mv "$work/m/scripts/main.js" "$work/m/scripts/main.mjs" && echo 'export const = 1;' >> "$work/m/scripts/main.mjs"
jq '.esmodules = ["scripts/main.mjs"]' "$work/m/module.json" > "$work/t" && mv "$work/t" "$work/m/module.json"
expect_fail "a .mjs script that does not parse fails" 'scripts/main.mjs does not parse'

reset; mv "$work/m/scripts" "$work/m/scripts.mjs"
jq '.esmodules = ["scripts.mjs/main.js"]' "$work/m/module.json" > "$work/t" && mv "$work/t" "$work/m/module.json"
grep -rl 'scripts/' "$work/m/scripts.mjs" | xargs -r sed -i 's#scripts/#scripts.mjs/#g'
expect_pass "a folder named like a script is walked, not parsed"

reset; echo '{ "FMC": {} }' > "$work/m/lang/en.json"
expect_fail "missing setting translation" 'translation "FMC.Settings.Enabled.Name" is missing'

reset; rm "$work/m/templates/card.hbs"
expect_fail "missing own template" 'uses template "templates/card.hbs", which does not exist'

reset; jq '.esmodules = ["scripts/nope.js"]' "$work/m/module.json" > "$work/t" && mv "$work/t" "$work/m/module.json"
expect_fail "manifest points at a missing file" 'points at "scripts/nope.js"'

reset; echo 'Hooks.once("init", () => { throw new Error("boom") })' >> "$work/m/scripts/main.js"
expect_fail "init hook throws" 'hook threw'

reset; mkdir -p "$work/m/.github"; echo '{"include":["module.json","scripts"]}' > "$work/m/.github/foundry-module.json"
expect_fail "include list misses referenced files" 'missing from module.zip: styles/fixture.css'

reset; mkdir -p "$work/m/.github"; echo '{"include":["module.json","scripts","styles","lang","templates"],"build":"mkdir -p built && echo hi > built/x","lint":"test -f module.json"}' > "$work/m/.github/foundry-module.json"
expect_pass "include list, build and lint commands"

reset; mkdir -p "$work/m/.github"; echo '{"lint":"false"}' > "$work/m/.github/foundry-module.json"
expect_fail "failing lint command fails the check" 'Lint (false)'

reset; jq 'del(.languages)' "$work/m/module.json" > "$work/t" && mv "$work/t" "$work/m/module.json"
mkdir -p "$work/m/.github"; echo '{"requireLanguages":false,"importTest":false}' > "$work/m/.github/foundry-module.json"
expect_pass "requireLanguages and importTest can be turned off"

for tag in v1.2 v1.2.3-beta.1 1.2.3 v01.2.3; do
  reset
  if (cd "$work/m" && bash "$here/../scripts/package.sh" "$tag") >/dev/null 2>&1; then
    echo "FAIL package.sh accepted $tag"; failures=$((failures + 1)); else echo "ok   package.sh rejects $tag"; fi
done
reset
if (cd "$work/m" && bash "$here/../scripts/package.sh" v1.2.3) >/dev/null 2>&1 \
  && [ "$(jq -r .version "$work/m/module.json")" = 1.2.3 ] \
  && [ "$(jq -r .download "$work/m/module.json")" = "https://github.com/$GITHUB_REPOSITORY/releases/download/v1.2.3/module.zip" ] \
  && unzip -l "$work/m/module.zip" | grep -q "lang/en.json"; then
  echo "ok   package.sh v1.2.3 stamps the manifest and builds the zip"
else echo "FAIL package.sh v1.2.3"; failures=$((failures + 1)); fi
reset; printf 'inheritance: true\n' >"$work/m/.coderabbit.yaml"; printf '# notes\n' >"$work/m/CLAUDE.md"
if (cd "$work/m" && bash "$here/../scripts/package.sh" v1.2.3) >/dev/null 2>&1 \
  && ! zipinfo -1 "$work/m/module.zip" | grep -qE '^(\.coderabbit\.yaml|CLAUDE\.md)$'; then
  echo "ok   package.sh leaves .coderabbit.yaml and CLAUDE.md out of the zip"
else echo "FAIL review and agent files shipped in module.zip"; failures=$((failures + 1)); fi

# notify-site.sh against a stub gh: it records its arguments and exits with $STUB_EXIT.
mkdir -p "$work/bin"
cat >"$work/bin/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$STUB_ARGS"
[ "${STUB_EXIT:-0}" = 0 ] || echo "HTTP 403: Resource not accessible by personal access token" >&2
exit "${STUB_EXIT:-0}"
EOF
chmod +x "$work/bin/gh"
notify() { env PATH="$work/bin:$PATH" STUB_ARGS="$work/gh.args" GH_TOKEN=dummy "$@" bash "$here/../scripts/notify-site.sh" >"$work/out.log" 2>&1; }
rm -f "$work/gh.args"
if notify STUB_EXIT=0 SITE_REPOSITORY=dxcufgb/FVTT-dev-showcase VERSION_INPUT=1.2.3 \
  && grep -qx 'repos/dxcufgb/FVTT-dev-showcase/dispatches' "$work/gh.args" \
  && grep -qx 'event_type=module-released' "$work/gh.args" \
  && grep -qx "client_payload\[repository\]=$GITHUB_REPOSITORY" "$work/gh.args" \
  && grep -qx 'client_payload\[tag\]=v1.2.3' "$work/gh.args"; then
  echo "ok   notify-site.sh sends module-released with the repository and tag"
else echo "FAIL notify-site.sh dispatch"; cat "$work/out.log"; failures=$((failures + 1)); fi
rm -f "$work/gh.args"
if notify STUB_EXIT=0 SITE_REPOSITORY=dxcufgb/FVTT-dev-showcase EVENT_TAG=v2.0.0 VERSION_INPUT= \
  && grep -qx 'client_payload\[tag\]=v2.0.0' "$work/gh.args"; then
  echo "ok   notify-site.sh uses the tag of a release published by hand"
else echo "FAIL notify-site.sh tag of a published release"; failures=$((failures + 1)); fi
if notify STUB_EXIT=1 SITE_REPOSITORY=dxcufgb/FVTT-dev-showcase VERSION_INPUT=1.2.3 \
  && grep -q '::warning::Could not ask dxcufgb/FVTT-dev-showcase to rebuild: HTTP 403' "$work/out.log" \
  && ! grep -q dummy "$work/out.log"; then
  echo "ok   a failed ping is a warning, not a failure, and does not print the token"
else echo "FAIL notify-site.sh failed ping"; cat "$work/out.log"; failures=$((failures + 1)); fi
rm -f "$work/gh.args"
if notify STUB_EXIT=0 SITE_REPOSITORY='bad repo; rm -rf /' VERSION_INPUT=1.2.3 \
  && grep -q '::warning::site-repository must be owner/repo' "$work/out.log" && [ ! -e "$work/gh.args" ]; then
  echo "ok   notify-site.sh refuses a malformed site-repository without calling gh"
else echo "FAIL notify-site.sh malformed site-repository"; failures=$((failures + 1)); fi

# coderabbit-review.sh against the same stub gh.
review() { env PATH="$work/bin:$PATH" STUB_ARGS="$work/gh.args" GH_TOKEN=dummy "$@" bash "$here/../scripts/coderabbit-review.sh" >"$work/out.log" 2>&1; }
rm -f "$work/gh.args"
if review STUB_EXIT=0 PR_NUMBER=7 \
  && grep -qx "repos/$GITHUB_REPOSITORY/issues/7/comments" "$work/gh.args" \
  && grep -qx 'body=@coderabbitai review' "$work/gh.args" \
  && grep -q 'Asked CodeRabbit to review #7.' "$work/out.log"; then
  echo "ok   coderabbit-review.sh comments @coderabbitai review on the pull request"
else echo "FAIL coderabbit-review.sh comment"; cat "$work/out.log"; failures=$((failures + 1)); fi
if review STUB_EXIT=1 PR_NUMBER=7 \
  && grep -q '::warning::Could not ask CodeRabbit to review #7: HTTP 403' "$work/out.log" \
  && ! grep -q dummy "$work/out.log"; then
  echo "ok   a refused comment is a warning, not a failure, and does not print the token"
else echo "FAIL coderabbit-review.sh refused comment"; cat "$work/out.log"; failures=$((failures + 1)); fi
rm -f "$work/gh.args"
rm -f "$work/gh.args"
if review STUB_EXIT=0 PR_NUMBER=7 GH_TOKEN= \
  && grep -q '::warning::The repository secret CODERABBIT_TRIGGER_TOKEN is not set' "$work/out.log" && [ ! -e "$work/gh.args" ]; then
  echo "ok   coderabbit-review.sh without a token warns without calling gh"
else echo "FAIL coderabbit-review.sh without a token"; cat "$work/out.log"; failures=$((failures + 1)); fi
rm -f "$work/gh.args"
if review STUB_EXIT=0 PR_NUMBER= \
  && grep -q '::warning::No pull request number' "$work/out.log" && [ ! -e "$work/gh.args" ]; then
  echo "ok   coderabbit-review.sh without a pull request warns without calling gh"
else echo "FAIL coderabbit-review.sh without a pull request"; failures=$((failures + 1)); fi

# dependency-automerge.sh against a stub gh that serves a pull request from $AM/ and logs every call to $AM/calls.
AM="$work/am"; mkdir -p "$AM/bin"
cat >"$AM/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$AM/calls"
case "$*" in
  "api repos/"*"/commits?per_page=100") cat "$AM/commits.json" ;;
  "api repos/"*"/files?per_page=100") cat "$AM/files.json" ;;
  "api --method POST "*"/reviews "*) [ -z "${AM_REVIEW_FAIL:-}" ] || { echo "HTTP 422: GitHub Actions is not permitted to approve pull requests." >&2; exit 1; } ;;
  "pr merge "*) [ -z "${AM_MERGE_FAIL:-}" ] || { echo "Pull request auto merge is not allowed for this repository" >&2; exit 1; } ;;
  "api repos/"*) cat "$AM/pr.json" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$AM/bin/gh"
sha=0123456789abcdef0123456789abcdef01234567
# am_pr AUTHOR BODY [HEAD_REPO]; am_commits LOGIN...; am_files FILE...
am_pr() {
  jq -n --arg a "$1" --arg b "$2" --arg h "${3:-$GITHUB_REPOSITORY}" --arg s "$sha" --argjson c "${AM_NCOMMITS:-1}" \
    --argjson f "${AM_NFILES:-1}" '{user: {login: $a, type: (if ($a | endswith("[bot]")) then "Bot" else "User" end)},
    head: {sha: $s, repo: {full_name: $h}}, state: "open", draft: false, body: $b, commits: $c, changed_files: $f}' >"$AM/pr.json"
}
am_commits() { printf '%s\n' "$@" | jq -R '{author: {login: .}}' | jq -s . >"$AM/commits.json"; AM_NCOMMITS=$#; }
am_files() { printf '%s\n' "$@" | jq -R '{filename: .}' | jq -s . >"$AM/files.json"; AM_NFILES=$#; }
automerge() { rm -f "$AM/calls"; env AM="$AM" PATH="$AM/bin:$PATH" GH_TOKEN=dummy PR_NUMBER=9 "$@" bash "$here/../scripts/dependency-automerge.sh" >"$work/out.log" 2>&1; }
approved() { grep -q "^api --method POST repos/$GITHUB_REPOSITORY/pulls/9/reviews -f event=APPROVE -f commit_id=$sha " "$AM/calls" \
  && grep -qx "pr merge 9 --repo $GITHUB_REPOSITORY --auto --squash --match-head-commit $sha" "$AM/calls"; }
not_approved() { grep -q "$1" "$work/out.log" && ! grep -qE 'reviews|pr merge' "$AM/calls"; }
am_ok() { echo "ok   automerge: $1"; }
am_fail() { echo "FAIL automerge: $1"; cat "$work/out.log"; failures=$((failures + 1)); }
dependabot_group=$'Bumps the actions group with 2 updates in the / directory: [actions/setup-node](https://x) and [raven-actions/actionlint](https://y).\n\nUpdates `actions/setup-node` from 7.1.0 to 7.2.0\n- [Release notes](https://x)\n<li>Bump handlebars from 4.7.9 to 5.0.0 by @dependabot</li>\n\nUpdates `raven-actions/actionlint` from 2.2.0 to 2.2.1\n'
# shellcheck disable=SC2016 # literal Markdown backticks
renovate_body() { printf 'This PR contains the following updates:\n\n| Package | Change | Age |\n|---|---|---|\n%s\n\n---\n\n### Release Notes\n| not | a `9.0.0` → `10.0.0` row |\n' "$1"; }

am_commits 'dependabot[bot]'; am_files .github/workflows/ci.yml .github/workflows/release.yml; am_pr 'dependabot[bot]' "$dependabot_group"
if automerge && approved; then am_ok "a grouped Dependabot patch/minor update is approved and set to auto-merge"; else am_fail "grouped Dependabot update"; fi
am_files package.json package-lock.json; am_pr 'dependabot[bot]' $'Bumps [undici](https://github.com/nodejs/undici) from 6.29.0 to 6.30.1.\n- [Release notes](https://x)'
if automerge && approved; then am_ok "a single Dependabot minor update is approved"; else am_fail "single Dependabot update"; fi
am_commits 'renovate[bot]'; am_files requirements-dev.txt
# shellcheck disable=SC2016 # literal Markdown backticks
am_pr 'renovate[bot]' "$(renovate_body '| [ruff](https://r) | `==0.17.7` → `==0.17.8` | ![age](https://a) |')"
if automerge && approved; then am_ok "a Renovate 0.x patch update is approved (rows after the table are ignored)"; else am_fail "Renovate patch update"; fi
# shellcheck disable=SC2016 # literal Markdown backticks
am_pr 'renovate[bot]' "$(renovate_body '| [ruff](https://r) | `==0.17.8` → `==0.18.0` | ![age](https://a) |')"
if automerge && not_approved '0.x minor update (treated as major)'; then am_ok "a 0.x minor update is left for a person"; else am_fail "0.x minor update"; fi
# shellcheck disable=SC2016 # literal Markdown backticks
am_pr 'renovate[bot]' "$(renovate_body '| actions/checkout | `abc1234` -> `def5678` | |')"
if automerge && not_approved "'abc1234' is not a plain version"; then am_ok "a digest-only update is left for a person"; else am_fail "digest update"; fi
am_commits 'dependabot[bot]'; am_files .github/workflows/ci.yml; am_pr 'dependabot[bot]' $'Bumps [actions/checkout](https://x) from 6.0.2 to 7.0.0.'
if automerge && not_approved '6.0.2 → 7.0.0 is a major update'; then am_ok "a major update is left for a person"; else am_fail "major update"; fi
am_pr 'dependabot[bot]' "${dependabot_group/with 2 updates in the \/ directory/with 3 updates}"
if automerge && not_approved "read 2 of the group's 3 updates"; then am_ok "a group whose updates are not all readable is left for a person"; else am_fail "incomplete group"; fi
am_pr 'dependabot[bot]' "${dependabot_group/with 2 updates/with some updates}"
if automerge && not_approved "the number of updates in the group can't be read"; then am_ok "a group without a readable count is left for a person"; else am_fail "unreadable group count"; fi
am_commits 'dependabot[bot]'; am_files .github/workflows/ci.yml
am_pr 'dependabot[bot]' $'Bumps [x/y](https://x) from 1.2.3 to 9223372036854775808.2.4.'
if automerge && not_approved "'9223372036854775808.2.4' is not a plain version"; then am_ok "a version part too large to compare is left for a person"; else am_fail "oversized version part"; fi
am_pr 'dependabot[bot]' $'Bumps the actions group with 2 updates in the / directory: [a/b](https://x) and [c/d](https://y).\n\nUpdates `a/b` from 1.2.3 to 1.2.4\n\nUpdates `c/d` from 1.0.0 to 2.0.0 **This update includes a security fix.**\n'
if automerge && not_approved "read 1 of the group's 2 updates"; then am_ok "a group with a readable patch and an unreadable major is left for a person"; else am_fail "mixed readable/unreadable group"; fi
am_commits 'renovate[bot]'
# shellcheck disable=SC2016 # literal Markdown backticks
am_pr 'renovate[bot]' "$(renovate_body '| [left-pad](https://l) | `^1.2.3` → `^1.3.0` | |')"
if automerge && not_approved "'\^1.2.3' is not a plain version"; then am_ok "a version range is left for a person"; else am_fail "version range"; fi
am_commits 'dependabot[bot]'; am_files package.json; jq '.[0].previous_filename = "scripts/main.js"' "$AM/files.json" >"$AM/f.json" && mv "$AM/f.json" "$AM/files.json"
am_pr 'dependabot[bot]' "$dependabot_group"
if automerge && not_approved 'files that are not dependency files: scripts/main.js'; then am_ok "a file renamed from a non-dependency file stops it"; else am_fail "renamed file"; fi
am_files package.json
am_commits 'dependabot[bot]' dxcufgb; am_pr 'dependabot[bot]' "$dependabot_group"
if automerge && not_approved "1 commit(s) not authored by dependabot\[bot\]"; then am_ok "a commit by anyone else stops it"; else am_fail "foreign commit"; fi
am_commits 'dependabot[bot]'; am_files package.json scripts/main.js; am_pr 'dependabot[bot]' "$dependabot_group"
if automerge && not_approved 'files that are not dependency files: scripts/main.js'; then am_ok "a non-dependency file stops it"; else am_fail "non-dependency file"; fi
am_files package.json; am_pr 'dependabot[bot]' "$dependabot_group" someone/fork
if automerge && not_approved 'the branch is not in this repository'; then am_ok "a branch from another repository is left alone"; else am_fail "fork branch"; fi
am_pr dxcufgb "$dependabot_group"
if automerge && grep -q 'not Dependabot or Renovate; nothing to do' "$work/out.log" && ! grep -qE 'reviews|pr merge|commits' "$AM/calls"; then
  am_ok "a person's pull request is not touched"; else am_fail "person's pull request"; fi
am_pr 'dependabot[bot]' "$dependabot_group"
if ! automerge AM_REVIEW_FAIL=1 && grep -q '::error::Could not approve #9: HTTP 422' "$work/out.log" \
  && grep -q 'Allow GitHub Actions to create and approve pull requests' "$work/out.log" && ! grep -q 'pr merge' "$AM/calls"; then
  am_ok "a refused approval fails with the setting to turn on"; else am_fail "refused approval"; fi
if ! automerge AM_MERGE_FAIL=1 && grep -q '::error::Approved #9 but could not turn on auto-merge' "$work/out.log" \
  && grep -q 'Allow auto-merge' "$work/out.log"; then
  am_ok "a refused auto-merge fails with the setting to turn on"; else am_fail "refused auto-merge"; fi

echo
if [ "$failures" -eq 0 ]; then echo "All tests passed."; else echo "$failures test(s) failed."; exit 1; fi

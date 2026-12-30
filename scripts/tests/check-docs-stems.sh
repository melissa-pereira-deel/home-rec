#!/usr/bin/env bash
#
# Prove every Stems guard in scripts/check-docs.sh can fail, and the one on the
# statics of the menu that Stems has a row in.
#
#   scripts/tests/check-docs-stems.sh
#
# A guard that has never been seen failing is a guard nobody knows works: the
# ghost-file check reported success for months while looking at one file. Each
# case copies the repository's files (tracked and untracked, as they are on
# disk) into a temporary git repository, seeds one violation, runs the copy's
# check-docs.sh and asserts both the exit status and the message that names
# the violation. The paired passing cases show the same inputs, fixed, pass.
#
# The cases don't start from the state the checkout happens to be in, or adding a
# model, switching Stems on and withdrawing the model would each fail them all on
# the day that matters. to_start puts the copy into one state first: Stems off,
# no model, nothing shipped, and short documents of its own. Whether the real
# documents and catalog are right is for check-docs.sh itself, which CI runs too.
#
# Release mode is exercised against local URLs only (a file:// page, and a
# closed port for the fetch failure), so this never touches the network. Its
# cases assert the Stems lines only: the rest of --release needs a real DMG
# and tag, which a temporary copy does not have. check-docs.sh accepts a
# non-HTTPS Privacy URL only when HOME_REC_CHECK_DOCS_HARNESS=1, which is set
# here for every case; the one case that proves the refusal unsets it.
#
# Plain shell, portable between GNU and BSD tools, like check-docs.sh.

set -uo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
export HOME_REC_CHECK_DOCS_HARNESS=1
export HOME_REC_PRIVACY_URL="http://127.0.0.1:9/privacy"   # For a case that names no page: never the live one.
work=$(mktemp -d "${TMPDIR:-/tmp}/check-docs-stems.XXXXXX") || exit 2
trap 'rm -rf "$work"' EXIT

passed=0
failed=0
case_dir=
output=
status=

# What the cases start from. They look for these exact texts.
catalog=HomeRec/HomeRec/Stems/ModelCatalog.swift
shipped_list=HomeRec/HomeRecTests/Stems/ShippedModels.swift
stems_feature=HomeRec/HomeRec/Stems/StemsFeature.swift
security=SECURITY.md
empty_catalog="static let shipped = ModelCatalog(entries: [], revokedModelIDs: [], recommendedModelID: nil)"
empty_list="static let all: [ShippedModel] = []"
security_dark="Home Rec makes exactly one kind of network request"
readme_anchor="Sparkle checks for signed updates"
runlog_file=docs/manual-acceptance.md
runlog_template="- Stems: full, 8 GB M1 (MODEL, macOS VERSION) and 16 GB (MODEL, macOS VERSION)"
runlog_anchor='- Tested source commit: `1111111111111111111111111111111111111111`'

# The sentences that are true only while Stems is off: check-docs.sh has the one list.
stems_off_sentences=()
eval "$(sed -n '/^stems_off_sentences=(/,/^)/p' "$repo/scripts/check-docs.sh")"

# off_sentences FILE: prints those of one document, a paragraph each.
off_sentences() {
  local pair
  for pair in ${stems_off_sentences[@]+"${stems_off_sentences[@]}"}; do
    [ "${pair%%|*}" != "$1" ] || printf '%s\n\n' "${pair#*|}"
  done
}

# rewrite FILE PATTERN NEW: replaces what the pattern finds, which must be there once.
rewrite() {
  PATTERN="$2" NEW="$3" perl -0777 -pi -e '
    BEGIN { $n = 0 } $n += s/$ENV{PATTERN}/$ENV{NEW}/gm; END { $? = 1 if $n != 1 }' "$1" \
    || { echo "The cases can't start: $1 has no single $3"; exit 2; }
}

# A comment, a string, or anything else that is no bracket; then the brackets
# around them. Group 1 is what calls itself, so it must come first in a pattern.
apart='//[^\n]*|/\*(?s:.*?)\*/|"(?:[^"\\\n]|\\.)*"|[^()\[\]"]'
brackets="([(\\[](?:$apart|(?1))*[)\\]])"

# to_start DIR: puts a copy of the repository, in whatever state, into the first one.
to_start() {
  local version doc
  version=$(sed -n 's/.*MARKETING_VERSION = \([0-9.]*\);.*/\1/p' "$1/HomeRec/HomeRec.xcodeproj/project.pbxproj" | head -1)
  rewrite "$1/$catalog" "static let shipped\\b[^=\\n]*=\\s*(?:ModelCatalog|\\.init)\\s*$brackets" "$empty_catalog"
  rewrite "$1/$shipped_list" "static let all\\b[^=\\n]*=\\s*$brackets" "$empty_list"
  rewrite "$1/$stems_feature" '^[ \t]*static let isShipping\s*=.*$' "    static let isShipping = false"
  rewrite "$1/scripts/check-docs.sh" '^stems_model_line=.*$' 'stems_model_line=""'
  printf '# Home Rec\n\nbadge/Version-%s-blue\n\nRecords audio. %s.\n\n**Version:** %s |\n' \
    "$version" "$readme_anchor" "$version" > "$1/README.md"
  off_sentences README.md >> "$1/README.md"
  printf '# Security\n\n%s: it checks for updates.\n' "$security_dark" > "$1/$security"
  printf 'Home Rec\n' > "$1/NOTICE"
  printf '# Changelog\n\n## [Unreleased]\n\n### Fixed\n\n- A take is saved.\n\n## [1.2.0]\n\n### Fixed\n\n- An old take.\n\n## [1.1.3]\n\n### Fixed\n\n- An older take.\n' \
    > "$1/CHANGELOG.md"
  rm -f "$1/HomeRec/HomeRec/Credits.rtf"
  for doc in docs/stems-dev.md docs/design-system.md docs/distribution/releasing.md; do
    { printf '# A document\n\n'; off_sentences "$doc"; } > "$1/$doc"
  done
  printf '# Manual acceptance\n\n%s\n\n%s\n\n# Run log\n\n## v%s — a pass, 2026-01-02\n\n%s\n- Tested DMG SHA-256: `%064d`\n\n## v1.2.0 — an older pass, 2026-01-01\n\nIt worked.\n' \
    "$(off_sentences "$runlog_file")" "$runlog_template" "$version" "$runlog_anchor" 2 > "$1/$runlog_file"
}

# The working tree's files in that state, as a git repository with everything
# staged, so `git ls-files` sees what the real checkout would.
start="$work/start"
mkdir "$start"
git -C "$repo" ls-files -z --cached --others --exclude-standard \
  | while IFS= read -r -d '' f; do [ -e "$repo/$f" ] && printf '%s\0' "$f"; done \
  | (cd "$repo" && tar -cf - --null -T -) \
  | (cd "$start" && tar -xf -)
to_start "$start"
(cd "$start" && git init -q && git add -A) || exit 2

# A copy of it for one case.
fresh_copy() {
  case_dir="$work/$1"
  cp -R "$start" "$case_dir" || exit 2
}

# Literal, in-place replacement; sed -i differs between GNU and BSD.
replace() {
  # Text that is no longer there would leave the copy unchanged, and a case
  # that expects a failure would then blame the guard, or pass for no reason.
  if ! OLD="$2" NEW="$3" perl -0777 -pi -e '
      BEGIN { $n = 0 } $n += s/\Q$ENV{OLD}\E/$ENV{NEW}/g; END { $? = 1 if !$n }' "$case_dir/$1"; then
    echo "  FAIL  $1 no longer contains: $2"
    failed=$((failed + 1))
  fi
}

stage() { (cd "$case_dir" && git add -A); }

run_check() {
  output=$(cd "$case_dir" && "$@" 2>&1)
  status=$?
  output=$(printf '%s\n' "$output" | sed "s/$(printf '\033')\\[[0-9;]*m//g")
}

# expect NAME EXIT-STATUS|any MUST-CONTAIN [MUST-NOT-CONTAIN]
expect() {
  local name=$1 want=$2 needle=$3 forbidden=${4:-}
  local why=
  if [ "$want" != any ] && [ "$status" != "$want" ]; then
    why="exit $status, wanted $want"
  elif ! grep -qF -- "$needle" <<< "$output"; then
    why="output lacks: $needle"
  elif [ -n "$forbidden" ] && grep -qF -- "$forbidden" <<< "$output"; then
    why="output contains: $forbidden"
  fi
  if [ -z "$why" ]; then
    printf '  ok    %s\n' "$name"
    passed=$((passed + 1))
  else
    printf '  FAIL  %s (%s)\n' "$name" "$why"
    printf '%s\n' "$output" | sed -n '/^Stems disclosure:/,/^$/p' | sed 's/^/        /'
    failed=$((failed + 1))
  fi
}

model_line="Separation model: test-model 1.0 (harness line)"

# What the flip adds to README's sentence about what goes over the network.
readme_disclosed="The model is downloaded only if you turn on Stems and press Download. Sparkle checks for signed updates"

# The catalog with one model pinned, and with that one withdrawn.
pinned_entry='ModelEntry(
            id: "test-model", version: "1.0.0", contract: ModelContract.cacSTFTHTDemucsV1, // One, not [].
            displayName: "Test (model)", url: URL(string: "https://example.com/test-model-1.0.0.aar")!,
            archiveBytes: 48_000_000, archiveSHA256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            installedBytes: 90_000_000,
            licence: ModelLicence(statement: "MIT license", url: URL(string: "https://example.com/terms")!, termsHash: "1"),
            publisher: "A publisher", trainingData: "songs, [all] of them"
        )'
pinned_catalog="static let shipped = ModelCatalog(entries: [
        $pinned_entry,
    ], revokedModelIDs: [], recommendedModelID: nil)"
withdrawn_catalog='static let shipped = ModelCatalog(entries: [], revokedModelIDs: ["test-model"], recommendedModelID: nil)'

# The same model in the list of what has shipped.
one_shipped="static let all: [ShippedModel] = [
        ShippedModel(id: \"test-model\", version: \"1.0.0\", contract: \"cac-stft-htdemucs-v1\",
                     terms: \"MIT license\", termsAddress: \"https://example.com/terms\", termsHash: \"1\",
                     address: \"https://example.com/test-model-1.0.0.aar\", bytes: 48000000, // Not [0].
                     sha256: \"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"),
    ]"

security_disclosed="Home Rec makes two kinds of network request"

# What the run log says once Stems was tried on real Macs.
runlog_line="- Stems: full, 8 GB M1 (MacBook Air, macOS 15.7) and 16 GB (Mac mini, macOS 26.6)"

# The notes of the version that switches Stems on.
changelog_shipped="## [1.3.0]

### Added

- **Stems** — Splits each new recording into four stems."

# Everything a shipping release changes, in one place.
flip_on() {
  local pair
  for pair in ${stems_off_sentences[@]+"${stems_off_sentences[@]}"}; do
    replace "${pair%%|*}" "${pair#*|}" "Stems is there."
  done
  replace "$catalog" "$empty_catalog" "$pinned_catalog"
  replace "$shipped_list" "$empty_list" "$one_shipped"
  replace "$security" "$security_dark" "$security_disclosed"
  replace "$stems_feature" \
    "static let isShipping = false" "static let isShipping = true"
  replace scripts/check-docs.sh 'stems_model_line=""' "stems_model_line=\"$model_line\""
  replace README.md "$readme_anchor" "$readme_disclosed"
  printf '\n%s\n' "$model_line" >> "$case_dir/NOTICE"
  printf '{\\rtf1\\ansi\n%s\\par\n}\n' "$model_line" > "$case_dir/HomeRec/HomeRec/Credits.rtf"
  replace CHANGELOG.md "## [1.2.0]" "$changelog_shipped

## [1.2.0]"
  replace "$runlog_file" "$runlog_anchor" "$runlog_anchor
$runlog_line"
  stage
}

checkdocs=scripts/check-docs.sh

echo "Stems and menu guards in check-docs.sh:"

fresh_copy baseline
run_check "$checkdocs"
expect "the state that the cases start from passes" 0 "No semaphores, sleeps or blocking waits"

# --- the checkout, in each state it will be in -------------------------------
# starts_alike NAME: the copy, as another checkout, still gives the same start.
starts_alike() {
  to_start "$case_dir"
  output=$(diff -r --exclude=.git "$start" "$case_dir" 2>&1 && echo "the same start")
  status=$?
  expect "$1" 0 "the same start"
}

fresh_copy state-pinned
replace "$catalog" "$empty_catalog" "$pinned_catalog"
run_check "$checkdocs"
expect "a model may be in the catalog before Stems is switched on" 0 \
  "✓ ModelCatalog.shipped can be read: 1 pinned, 0 withdrawn" "✗"
starts_alike "a checkout with a model pinned doesn't change what the cases start from"

fresh_copy state-shipping
flip_on
starts_alike "nor does one in which Stems ships"

fresh_copy state-withdrawn
flip_on
replace "$catalog" "$pinned_catalog" "$withdrawn_catalog"
starts_alike "nor one that has withdrawn its only model"

# --- the flag ----------------------------------------------------------------
fresh_copy flag-renamed
replace "$stems_feature" "static let isShipping = false" "static let isShippingNow = false"
run_check "$checkdocs"
expect "renamed flag fails loudly" 1 "Could not read one \`static let isShipping = true|false\` line"

fresh_copy flag-computed
replace "$stems_feature" "static let isShipping = false" "static let isShipping = Bool(\"false\")!"
run_check "$checkdocs"
expect "non-literal flag fails loudly" 1 "Could not read one"

# --- banned copy -------------------------------------------------------------
fresh_copy banned-swift
printf 'let seeded = "Make KARAOKE tracks"\n' > "$case_dir/HomeRec/HomeRec/Stems/Seeded.swift"
run_check "$checkdocs"
expect "banned word in a Swift string fails" 1 "Seeded.swift:1:let seeded = \"Make KARAOKE tracks\""

fresh_copy banned-readme
printf '\nWorks with Apple Music.\n' >> "$case_dir/README.md"
run_check "$checkdocs"
expect "banned phrase in README fails" 1 "README.md:"

fresh_copy banned-xcstrings
printf '{ "strings": { "x": { "comment": "vocal remover" } } }\n' > "$case_dir/HomeRec/HomeRec/Seeded.xcstrings"
stage
run_check "$checkdocs"
expect "banned phrase in an .xcstrings file fails" 1 "Seeded.xcstrings:1:"

# --- removed words -----------------------------------------------------------
fresh_copy removed-word
replace HomeRec/HomeRec/Stems/StemsCopy.swift '    static let off = "Off"' '    static let off = "Off"
    static let on = "On"'
run_check "$checkdocs"
expect "a removed word under a new name fails" 1 'static let on = "On"'

fresh_copy removed-size
replace HomeRec/HomeRec/Stems/StemsCopy.swift '"\(agree) \(size(bytes))"' '"Download \(size(bytes))"'
run_check "$checkdocs"
expect "the first design's Download button fails" 1 '"Download \(size(bytes))"'

fresh_copy removed-words-gone
replace HomeRec/HomeRec/Stems/StemsCopy.swift 'agree = "Agree and Download"' 'agree = "Download"'
run_check "$checkdocs"
expect "the button may be called Download, in its one line" 0 "✓ None of the first Stems design's words are back"

# --- flag against the docs ---------------------------------------------------
fresh_copy flip-complete
flip_on
run_check "$checkdocs"
expect "a complete flip passes" 0 "NOTICE carries the model line" "✗"

fresh_copy flag-on-old-readme
flip_on
replace README.md "$readme_disclosed" "$readme_anchor"
run_check "$checkdocs"
expect "flag on with the old README fails" 1 "Stems ships, but README does not say \"only if you turn on Stems\""

fresh_copy flag-on-old-claim
flip_on
printf '\nHome Rec makes one kind of network request.\n' >> "$case_dir/README.md"
run_check "$checkdocs"
expect "flag on with the old network claim fails" 1 "Stems ships, but README still says \"one kind of network request\""

fresh_copy flag-off-new-readme
replace README.md "$readme_anchor" "$readme_disclosed"
run_check "$checkdocs"
expect "flag off with the new README fails" 1 "Stems is dark, but README mentions it"

fresh_copy flag-off-system-word
printf '\nRecords system audio.\n' >> "$case_dir/README.md"
run_check "$checkdocs"
expect "\"system\" in README is not a Stems mention" 0 "Stems is dark and README does not mention it"

fresh_copy flag-off-described
printf '\nSplits each recording you make into\nvocals, drums, bass and everything else.\n' >> "$case_dir/README.md"
run_check "$checkdocs"
expect "a README description that avoids the word fails" 1 \
  "      Splits each recording you make into vocals, drums, bass and everything else." "but README mentions it"

fresh_copy flag-off-described-as-files
printf '\n- Get the vocals and the bass as separate files.\n' >> "$case_dir/README.md"
run_check "$checkdocs"
expect "so does one that names the instruments first" 1 "Stems is dark, but README describes it without naming it"

fresh_copy flag-off-recorder-talk
printf '\n- Isolate a running app\n- Record vocals or drums from a USB input. Keep separate takes.\n' >> "$case_dir/README.md"
run_check "$checkdocs"
expect "splitting and instruments in different sentences are recorder talk" 0 "README does not describe splitting a take"

fresh_copy flag-on-described
flip_on
printf '\nSplits each recording into vocals, drums, bass and other.\n' >> "$case_dir/README.md"
run_check "$checkdocs"
expect "once Stems ships, README may describe it" 0 "Stems ships and README no longer says" "✗"

fresh_copy flag-on-no-notice-line
flip_on
replace NOTICE "$model_line" ""
run_check "$checkdocs"
expect "flag on without the model line in NOTICE fails" 1 "Stems ships, but NOTICE lacks the model line"

fresh_copy flag-on-no-credits
flip_on
rm "$case_dir/HomeRec/HomeRec/Credits.rtf"
stage
run_check "$checkdocs"
expect "flag on without Credits fails" 1 "Stems ships, but HomeRec/HomeRec/Credits.rtf is missing"

fresh_copy flag-on-unset-model-line
flip_on
replace scripts/check-docs.sh "stems_model_line=\"$model_line\"" 'stems_model_line=""'
run_check "$checkdocs"
expect "flag on with an empty model line fails" 1 "stems_model_line in this script is empty"

# --- the catalog, and SECURITY.md --------------------------------------------
catalog_ok="✓ Stems ships, and the catalog offers a model or withdraws one"

fresh_copy catalog-pinned
flip_on
run_check "$checkdocs"
expect "flag on with a model pinned passes" 0 "$catalog_ok" "✗"

fresh_copy catalog-empty
flip_on
replace "$catalog" "$pinned_catalog" "$empty_catalog"
run_check "$checkdocs"
expect "flag on with nothing to offer and nothing withdrawn fails" 1 \
  "✗ Stems ships, but the catalog offers no model and withdraws none"

fresh_copy catalog-commented-out
flip_on
replace "$catalog" "$pinned_entry," "// $(printf '%s' "$pinned_entry" | tr '\n' ' ')
        /* \"later\" */"
run_check "$checkdocs"
expect "an entry in a comment is not one" 1 "✗ Stems ships, but the catalog offers no model and withdraws none"

fresh_copy catalog-withdraws
flip_on
replace "$catalog" "$pinned_catalog" "$withdrawn_catalog"
run_check "$checkdocs"
expect "a build that only withdraws a model passes" 0 "$catalog_ok" "✗"

fresh_copy catalog-dark
run_check "$checkdocs"
expect "while dark the catalog may be empty" 0 "✓ ModelCatalog.shipped can be read: 0 pinned, 0 withdrawn" "the catalog offers"

fresh_copy catalog-renamed
replace "$catalog" "static let shipped = " "static let current = "
run_check "$checkdocs"
expect "a catalog that can't be found fails, dark or not" 1 "✗ Could not read ModelCatalog.shipped: found 0 lines"

fresh_copy catalog-elsewhere
replace "$catalog" "$empty_catalog" "static let shipped = ModelCatalog(entries: [testModel])"
run_check "$checkdocs"
expect "so does an entry written somewhere else" 1 "write each entry in place"

fresh_copy catalog-computed
replace "$catalog" "$empty_catalog" "$pinned_catalog"
replace "$catalog" "archiveBytes: 48_000_000" "archiveBytes: 48 * megabyte"
run_check "$checkdocs"
expect "and a value that isn't a plain one" 1 "archiveBytes is not a plain number"

fresh_copy security-old-claim
flip_on
replace "$security" "$security_disclosed" "$security_dark"
run_check "$checkdocs"
expect "flag on with the old claim in SECURITY.md fails" 1 \
  "✗ Stems ships, but SECURITY.md still says \"one kind of network request\""

fresh_copy security-old-claim-wrapped
flip_on
replace "$security" "$security_disclosed" "Home Rec makes exactly one kind of
network request"
run_check "$checkdocs"
expect "also when the line breaks inside it" 1 "✗ Stems ships, but SECURITY.md still says"

fresh_copy security-missing
flip_on
rm "$case_dir/$security"
stage
run_check "$checkdocs"
expect "and without SECURITY.md" 1 "✗ Stems ships, but SECURITY.md is missing"

# --- the run log -------------------------------------------------------------
runlog_ok="✓ The newest run-log entry says on which Macs Stems was tried"
runlog_bad="✗ Stems ships, but the newest run-log entry has no line"
runlog_unfilled="✗ The Stems line of the newest run-log entry still has the template's words"

# runlog_says NAME TEXT: a shipping tree whose newest entry has TEXT for the line.
runlog_says() {
  fresh_copy "$1"
  flip_on
  replace "$runlog_file" "$runlog_line" "$2"
  run_check "$checkdocs"
}

fresh_copy runlog-full
flip_on
run_check "$checkdocs"
expect "a run log that names the Macs passes" 0 "$runlog_ok" "✗"
runlog_says runlog-short "- Stems: short, 16 GB (Mac mini, macOS 26.6)"
expect "so does the short list" 0 "$runlog_ok" "✗"

runlog_says runlog-template-only ""
expect "the line in the template above the entries is not enough" 1 "$runlog_bad"
replace "$runlog_file" "$runlog_template" ""
run_check "$checkdocs"
expect "nor is no line at all" 1 "$runlog_bad"
replace "$runlog_file" "It worked." "$runlog_line"
run_check "$checkdocs"
expect "nor one in an older entry" 1 "$runlog_bad"
runlog_says runlog-empty "- Stems: full,  "
expect "an empty line says nothing" 1 "$runlog_bad"
runlog_says runlog-other "- Stems: fine, on my Mac"
expect "nor does one that names neither list" 1 "$runlog_bad"
runlog_says runlog-placeholders "$runlog_template"
expect "the template's line has to be filled in" 1 "$runlog_unfilled"
runlog_says runlog-half-filled "- Stems: full, 8 GB M1 (MacBook Air, macOS 15.7) and 16 GB (Mac mini, macOS VERSION)"
expect "all of it" 1 "$runlog_unfilled"

runlog_incomplete="✗ Use one Stems line with each Mac and its macOS version"
runlog_says runlog-pending "- Stems: full, pending"
expect "a promise to test is not evidence" 1 "$runlog_incomplete"
runlog_says runlog-one-mac "- Stems: full, 8 GB M1 (MacBook Air, macOS 15.7)"
expect "the full list needs both machines" 1 "$runlog_incomplete"
runlog_says runlog-unnamed "- Stems: short, 16 GB (, macOS 26.6)"
expect "the model must be named" 1 "$runlog_incomplete"
runlog_says runlog-no-version "- Stems: short, 16 GB (iMac, macOS future)"
expect "the version must be numeric" 1 "$runlog_incomplete"
runlog_says runlog-double "$runlog_line
- Stems: short, 16 GB (iMac, macOS 26.6)"
expect "conflicting lines stop the release" 1 "$runlog_incomplete"

fresh_copy runlog-withdrawal
flip_on
replace "$catalog" "$pinned_catalog" "$withdrawn_catalog"
replace "$runlog_file" "$runlog_line" ""
run_check "$checkdocs"
expect "a release that only withdraws the model needs no line, and it says why" 0 \
  "• This release only withdraws a model, so the run log needs no Stems line" "✗"
fresh_copy runlog-replacement
flip_on
replace "$catalog" "], revokedModelIDs: []," "], revokedModelIDs: [\"older\"],"
replace "$runlog_file" "$runlog_line" ""
run_check "$checkdocs"
expect "one that offers a replacement does" 1 "$runlog_bad"

fresh_copy runlog-dark
run_check "$checkdocs"
expect "while Stems is off no line is asked for" 0 "• Stems is dark: the run log needs no Stems line yet" "✗"

# --- CHANGELOG while dark ----------------------------------------------------
fresh_copy changelog-dark
replace CHANGELOG.md "## [Unreleased]" "## [Unreleased]

### Added

- **Stems** — splits recordings."
run_check "$checkdocs"
expect "Stems in [Unreleased] while dark fails" 1 "CHANGELOG [Unreleased] mentions Stems while it is dark"

fresh_copy changelog-described
replace CHANGELOG.md "## [Unreleased]" "## [Unreleased]

### Added

- Separates each take into vocals,
  drums, bass and other."
run_check "$checkdocs"
expect "a description in [Unreleased] that avoids the word fails" 1 \
  "CHANGELOG [Unreleased] describes Stems while it is dark, without naming it"

fresh_copy changelog-system
replace CHANGELOG.md "## [Unreleased]
" "## [Unreleased]

### Changed

- **System audio** — filesystem and ecosystem changes; each word contains the letters of the singular noun.
"
run_check "$checkdocs"
expect "\"system\" in [Unreleased] is not a Stems mention" 0 "does not mention Stems while it is dark"

fresh_copy changelog-old-release
replace CHANGELOG.md "- An older take." "- An old Stems line."
run_check "$checkdocs"
expect "Stems in an older version's section is not checked" 0 "does not mention Stems while it is dark" "✗"

fresh_copy changelog-newest-dark
replace CHANGELOG.md "- An old take." "- **Stems** — splits recordings."
run_check "$checkdocs"
expect "but in the newest version's section it is, or a turned-back release would announce it" 1 \
  "✗ CHANGELOG [1.2.0] mentions Stems while it is dark"

fresh_copy changelog-newest-described
replace CHANGELOG.md "- An old take." "- Separates each take into vocals,
  drums, bass and other."
run_check "$checkdocs"
expect "also when it avoids the word" 1 "✗ CHANGELOG [1.2.0] describes Stems while it is dark, without naming it"

# --- CHANGELOG and the other documents once Stems ships ----------------------
changelog_bad="✗ Stems ships, but no version's section of CHANGELOG names it"

fresh_copy changelog-flip-forgotten
flip_on
replace CHANGELOG.md "- **Stems** — Splits each new recording into four stems." "- A take is saved faster."
run_check "$checkdocs"
expect "a release that doesn't say that it has Stems fails" 1 "$changelog_bad"

fresh_copy changelog-flip-other-word
flip_on
replace CHANGELOG.md "- **Stems** — Splits each new recording into four stems." "- A crash that stems from a full drive."
run_check "$checkdocs"
expect "the verb \"stems\" doesn't name the feature" 1 "$changelog_bad"

fresh_copy changelog-flip-unreleased
flip_on
replace CHANGELOG.md "$changelog_shipped" ""
replace CHANGELOG.md "## [Unreleased]" "## [Unreleased]

- **Stems** — Splits each new recording into four stems."
run_check "$checkdocs"
expect "so does one that says it under Unreleased, which the update dialog doesn't show" 1 "$changelog_bad"

fresh_copy changelog-flip-next
flip_on
replace CHANGELOG.md "## [1.3.0]" "## [1.3.1]

### Fixed

- A take is saved.

## [1.3.0]"
run_check "$checkdocs"
expect "the releases after it need not say it again" 0 "✓ CHANGELOG names Stems in a version's section" "✗"

output="${#stems_off_sentences[@]}"
status=$([ "${#stems_off_sentences[@]}" -ge 9 ] && echo 0 || echo 1)
expect "the list of sentences can be read" 0 ""
number=0
for pair in ${stems_off_sentences[@]+"${stems_off_sentences[@]}"}; do
  number=$((number + 1))
  file=${pair%%|*}
  sentence=${pair#*|}
  fresh_copy "sentence-left-$number"
  flip_on
  # As a document wraps it.
  printf '\n%s\n' "$(sed 's/ /\n/2' <<< "$sentence")" >> "$case_dir/$file"
  run_check "$checkdocs"
  expect "left when Stems ships: $sentence" 1 "✗ Stems ships, but $file still says \"$sentence\""
  fresh_copy "sentence-gone-$number"
  replace "$file" "$sentence" "In other words."
  run_check "$checkdocs"
  expect "reworded while Stems is off, sentence $number" 1 \
    "✗ $file no longer says \"$sentence\". Put it back, or put its new words in stems_off_sentences"
done

fresh_copy sentence-file-gone
flip_on
rm "$case_dir/docs/stems-dev.md"
stage
run_check "$checkdocs"
expect "a document that is gone fails, and is not taken for a corrected one" 1 "✗ docs/stems-dev.md is missing"

# A release that has withdrawn its model, and the ones after it: "switched off in
# released builds" is true again, or not, and their notes may be about anything.
fresh_copy withdrawn-asks-nothing
flip_on
replace "$catalog" "$pinned_catalog" "$withdrawn_catalog"
replace CHANGELOG.md "- **Stems** — Splits each new recording into four stems." "- A take is saved faster."
for doc in README.md docs/stems-dev.md docs/design-system.md docs/distribution/releasing.md "$runlog_file"; do
  { printf '# A document\n\n'; off_sentences "$doc"; cat "$case_dir/$doc"; } > "$case_dir/new.md"
  mv "$case_dir/new.md" "$case_dir/$doc"
done
stage
run_check "$checkdocs"
expect "a release that only withdraws a model is asked for neither" 0 \
  "• This release only withdraws a model, so CHANGELOG and the documents need not say that Stems is there" "✗"

# --- network allowlist -------------------------------------------------------
fresh_copy network-elsewhere
printf 'import Foundation\nlet s = URLSession.shared\n' > "$case_dir/HomeRec/HomeRec/Seeded.swift"
run_check "$checkdocs"
expect "networking API outside the downloader fails" 1 "      HomeRec/HomeRec/Seeded.swift"

fresh_copy network-import
printf 'import Network\n' > "$case_dir/HomeRec/HomeRec/Stems/Seeded.swift"
run_check "$checkdocs"
expect "import Network outside the downloader fails" 1 "Networking APIs outside"

fresh_copy network-downloader
printf 'import Foundation\nlet s = URLSession.shared\n' > "$case_dir/HomeRec/HomeRec/Stems/ModelDownloader.swift"
run_check "$checkdocs"
expect "networking API in the downloader passes" 0 "Networking APIs appear only in HomeRec/HomeRec/Stems/ModelDownloader.swift"

fresh_copy network-comment
printf '// Sparkle makes its own URLSession requests.\n' > "$case_dir/HomeRec/HomeRec/Seeded.swift"
run_check "$checkdocs"
expect "a comment naming the API passes" 0 "Networking APIs appear only in HomeRec/HomeRec/Stems/ModelDownloader.swift"

# --- quit and update paths ---------------------------------------------------
fresh_copy quit-path
printf '\nlet seededStemsCheck = StemJobRunner.self\n' >> "$case_dir/HomeRec/HomeRec/TerminationCoordinator.swift"
run_check "$checkdocs"
expect "a quit path naming stems fails" 1 "Quit or the update gate refers to stems"

fresh_copy gates-file
replace HomeRec/HomeRec/AppSafetyGates.swift "viewModel?.allowsProcessTermination ?? true" \
  "(viewModel?.allowsProcessTermination ?? true) && !stemQueue.isRunning"
run_check "$checkdocs"
expect "the quit predicate itself naming stems fails" 1 "AppSafetyGates.swift:"

fresh_copy gates-system-same-line
printf '\nlet seededInstallGate = stemQueue.isRunning && systemIdle\n' >> "$case_dir/HomeRec/HomeRec/UpdaterController.swift"
run_check "$checkdocs"
expect "\"system\" on the same line does not hide a stems reference" 1 "UpdaterController.swift:"

fresh_copy gates-system-only
printf '\nlet seededSubsystem = "com.apple.system.Filesystem"\n' >> "$case_dir/HomeRec/HomeRec/AppSafetyGates.swift"
run_check "$checkdocs"
expect "\"system\" alone is not a stems reference" 0 "Quit and the update gate name nothing from stems"

fresh_copy gates-missing
rm "$case_dir/HomeRec/HomeRec/AppSafetyGates.swift"
stage
run_check "$checkdocs"
expect "a missing gates file fails" 1 "Quit and update gate files are missing, so they cannot be checked for stems: HomeRec/HomeRec/AppSafetyGates.swift"

fresh_copy quit-call-site
replace HomeRec/HomeRec/HomeRecApp.swift "AppSafetyGates.isSafeToQuit(viewModel) }," \
  "AppSafetyGates.isSafeToQuit(viewModel) && !queue.isRunning },"
run_check "$checkdocs"
expect "a quit call site that adds to the predicate fails" 1 "HomeRec/HomeRec/HomeRecApp.swift must pass \`isSafeToQuit:"

fresh_copy install-call-site-inline
replace HomeRec/HomeRec/MenuBarController.swift "isSafeToInstall: { [weak viewModel] in AppSafetyGates.isSafeToInstall(viewModel) }" \
  "isSafeToInstall: { [weak viewModel] in
                viewModel?.allowsProcessTermination ?? false
            }"
run_check "$checkdocs"
expect "an update call site that rebuilds the predicate inline fails" 1 "HomeRec/HomeRec/MenuBarController.swift must pass \`isSafeToInstall:"

# recorder_names NAME FILE OLD NEW: seeds a stems term where recording or quitting
# would come to depend on it, and runs the check.
recorder_names() {
  fresh_copy "$1"
  replace "HomeRec/HomeRec/$2" "$3" "$4"
  run_check "$checkdocs"
}

recorder_names recorder-quit RecorderViewModel.swift "        isQuitting = true" "        isQuitting = true
        await stemQueue.finish()"
expect "a recorder that waits for stems as it quits fails" 1 "RecorderViewModel.swift:" "✓ Recording code names nothing from stems"

recorder_names recorder-is-quitting RecorderViewModel.swift "    private(set) var isQuitting = false" \
  "    private(set) var isQuitting = false { didSet { stemRunner.stop() } }"
expect "so does an isQuitting that tells stems" 1 "private(set) var isQuitting = false { didSet { stemRunner.stop() } }"

fresh_copy recording-file
printf '\nlet seededWriter = StemWriter.self\n' >> "$case_dir/HomeRec/HomeRec/WAVWriter.swift"
run_check "$checkdocs"
expect "a file-writing file naming stems fails" 1 "WAVWriter.swift:"

fresh_copy recording-file-new
printf 'let seededRecorder = StemJobQueue.self\n' > "$case_dir/HomeRec/HomeRec/NewRecorder.swift"
run_check "$checkdocs"
expect "and so does a new one that no list knows" 1 "HomeRec/HomeRec/NewRecorder.swift:1:"

fresh_copy recording-file-letters
printf '// The stems come later.\nlet seeded = (image.isTemplate, systemAudio)\n' > "$case_dir/HomeRec/HomeRec/NewRecorder.swift"
run_check "$checkdocs"
expect "a comment, or a word with the letters in it, passes" 0 "✓ Recording code names nothing from stems"

fresh_copy recording-file-trailing
printf 'let seeded = 1 // The stems come later.\nlet page = "https://a.b" // Also for stems.\n' > "$case_dir/HomeRec/HomeRec/NewRecorder.swift"
run_check "$checkdocs"
expect "nor does a comment at the end of a line of code" 0 "✓ Recording code names nothing from stems"

# recording_line NAME CODE: seeds a recording file with one line.
recording_line() {
  fresh_copy "$1"
  printf '%s\n' "$2" > "$case_dir/HomeRec/HomeRec/NewRecorder.swift"
  run_check "$checkdocs"
}
recording_line trailing-after-code 'let seeded = stemQueue.isRunning // Not now.'
expect "code before such a comment is still read" 1 "HomeRec/HomeRec/NewRecorder.swift:1:"
recording_line trailing-in-text 'log("a // b", stemQueue.isRunning)'
expect "so is code after a // in a text" 1 "HomeRec/HomeRec/NewRecorder.swift:1:"
recording_line trailing-in-nested-text 'log("\(ok ? "a // b" : stemQueue.name)")'
expect "or in a text inside a text" 1 "HomeRec/HomeRec/NewRecorder.swift:1:"
recording_line trailing-in-block '/* a // b */ stemQueue.stop()'
expect "or in a comment that ends before the code" 1 "HomeRec/HomeRec/NewRecorder.swift:1:"

recorder_names quit-drain HomeRecApp.swift "await viewModel?.finishForTermination()" "await viewModel?.finishForTermination()
                                await stems?.finish()"
expect "a quit that waits for stems after the take fails" 1 "✗ What Quit waits for refers to stems"

recorder_names quit-drain-comment HomeRecApp.swift "await viewModel?.finishForTermination()" \
  "await viewModel?.finishForTermination() // Never for stems."
expect "a comment there that says it doesn't passes" 0 "✓ What Quit waits for names nothing from stems"

recorder_names quit-drain-code HomeRecApp.swift "await viewModel?.finishForTermination()" \
  "await viewModel?.finishForTermination(); await stems?.finish() // The take first."
expect "code before a comment there does not" 1 "✗ What Quit waits for refers to stems"

recorder_names quit-delegate AppDelegate.swift "guard let terminationCoordinator else { return .terminateNow }" \
  "guard let terminationCoordinator, stemsComponents == nil else { return .terminateNow }"
expect "an answer to Quit that asks stems fails" 1 "✗ The app's answer to Quit refers to stems"

recorder_names update-release MenuBarController.swift "guard mayInstall else { return }" \
  "guard mayInstall, self?.stems?.line == nil else { return }"
expect "an update that waits for stems fails" 1 "✗ The release of a waiting update refers to stems"

recorder_names update-row OverflowMenu.swift "&& context.allowsUpdateInstall && context.updaterIsUsable" \
  "&& context.allowsUpdateInstall && context.updaterIsUsable && context.stems == nil"
expect "a Check for Updates row that asks stems fails" 1 "✗ The menu's Quit and Check for Updates rows refers to stems"

recorder_names update-tooltip OverflowMenu.swift "        if !context.allowsUpdateInstall {" \
  "        if !context.allowsUpdateInstall || context.stems != nil {"
expect "and so does its tooltip" 1 "✗ The tooltip of Check for Updates refers to stems"

recorder_names update-context MenuBarController.swift "allowsUpdateInstall: viewModel.allowsProcessTermination," \
  "allowsUpdateInstall: viewModel.allowsProcessTermination && queueIsEmpty,"
expect "a menu context that adds to the recorder's answer fails" 1 "must pass \`allowsUpdateInstall: viewModel.allowsProcessTermination,\`"

recorder_names quit-drain-gone HomeRecApp.swift "drain: { [weak viewModel] in" "finish: { [weak viewModel] in"
expect "a quit path that can't be found fails" 1 "Could not find \`drain: {\` in HomeRec/HomeRec/HomeRecApp.swift"

# --- the menu's statics --------------------------------------------------------
fresh_copy sixth-static
replace HomeRec/HomeRec/OverflowMenu.swift "    static var onCheckForUpdates: @MainActor () -> Void = {}" \
  "    static var onCheckForUpdates: @MainActor () -> Void = {}
    static var onStems: @MainActor () -> Void = {}"
run_check "$checkdocs"
expect "a sixth mutable static in the menu fails, without the private file" 1 "OverflowMenu has 6 mutable statics, over the 5"

fresh_copy sixth-static-elsewhere
replace HomeRec/HomeRec/Stems/StemsMenuEntries.swift "extension OverflowMenu {" \
  "extension OverflowMenu {
    private static var onStems: @MainActor () -> Void = {}"
run_check "$checkdocs"
expect "nor may an extension in another file add it" 1 "StemsMenuEntries.swift:"

fresh_copy sixth-static-comment
printf '\n// static var onStems, as a comment\n' >> "$case_dir/HomeRec/HomeRec/OverflowMenu.swift"
run_check "$checkdocs"
expect "a comment is not a static" 0 "OverflowMenu has 5 mutable statics"

# menu_static NAME CODE: adds CODE to the menu.
menu_static() {
  fresh_copy "$1"
  replace HomeRec/HomeRec/OverflowMenu.swift "    static var onCheckForUpdates: @MainActor () -> Void = {}" \
    "    static var onCheckForUpdates: @MainActor () -> Void = {}
$2"
  run_check "$checkdocs"
}
menu_static sixth-static-computed '    static var isBusy: Bool { false }
    private static var rows: Int { // = 2
        2
    }'
expect "a computed one keeps nothing, and isn't counted" 0 "OverflowMenu has 5 mutable statics"
menu_static sixth-static-optional '    static var last: Int? // { a comment }'
expect "one with neither a value nor a brace is stored" 1 "OverflowMenu has 6 mutable statics, over the 5"
menu_static sixth-static-observed '    static var last: Int? {
        // Tells nobody.
        didSet { print(1) }
    }'
expect "and so is one that is only observed" 1 "OverflowMenu has 6 mutable statics, over the 5"
menu_static sixth-static-second '    static var isBusy: Bool { false }; static var last = 1'
expect "a stored one after a computed one on its line counts" 1 "OverflowMenu has 6 mutable statics, over the 5"

fresh_copy menu-renamed
perl -pi -e 's/\bOverflowMenu\b/MoreMenu/g' "$case_dir"/HomeRec/HomeRec/*.swift "$case_dir"/HomeRec/HomeRec/Stems/*.swift
run_check "$checkdocs"
expect "a menu that can't be found fails" 1 "No file declares OverflowMenu"

# --- the Release-binary check's needle ---------------------------------------
fresh_copy dev-key-renamed
replace "$stems_feature" '"HomeRecStemsDevEnabled"' '"HomeRecStemsDeveloperMode"'
run_check "$checkdocs"
expect "renaming the developer key in Swift alone fails" 1 "does not list the developer key \"HomeRecStemsDeveloperMode\""

fresh_copy dev-key-both-renamed
replace "$stems_feature" '"HomeRecStemsDevEnabled"' '"HomeRecStemsDeveloperMode"'
replace scripts/check-release-binary.sh "  HomeRecStemsDevEnabled" "  HomeRecStemsDeveloperMode"
run_check "$checkdocs"
expect "renaming it in both places passes" 0 "searches for the developer key \"HomeRecStemsDeveloperMode\""

fresh_copy dev-key-added
replace "$stems_feature" '    static let devArchivePathDefaultsKey = ' '    static let devSomethingNewDefaultsKey = "HomeRecStemsDevSomethingNew"
    static let devArchivePathDefaultsKey = '
run_check "$checkdocs"
expect "a new developer key the binary check doesn't search for fails" 1 "does not list the developer key \"HomeRecStemsDevSomethingNew\""

fresh_copy dev-key-computed
replace "$stems_feature" '"HomeRecStemsDevArchivePath"' '"HomeRecStems" + "DevArchivePath"'
run_check "$checkdocs"
expect "a developer key that can't be read fails" 1 "A developer key in"

fresh_copy preview-unchecked
replace scripts/build-preview.sh 'scripts/check-release-binary.sh "$app"' '# scripts/check-release-binary.sh "$app"'
run_check "$checkdocs"
expect "a Preview build that is not searched for developer keys fails" 1 "scripts/build-preview.sh must run"

fresh_copy preview-checked-late
replace scripts/build-preview.sh 'scripts/check-release-binary.sh "$app"' ''
printf 'scripts/check-release-binary.sh "$app"\n' >> "$case_dir/scripts/build-preview.sh"
run_check "$checkdocs"
expect "nor may it be searched only after it is installed" 1 "scripts/build-preview.sh must run"

binary_check='scripts/check-release-binary.sh "$APP"'
dmg_wrong="✗ scripts/build-dmg.sh must run"

fresh_copy dmg-unchecked
replace scripts/build-dmg.sh "$binary_check" "# $binary_check"
run_check "$checkdocs"
expect "a release that is not searched for developer keys fails" 1 "$dmg_wrong"

fresh_copy dmg-ignored
replace scripts/build-dmg.sh "$binary_check" "$binary_check || true"
run_check "$checkdocs"
expect "nor may what the search found be ignored" 1 "$dmg_wrong"

fresh_copy dmg-checked-late
replace scripts/build-dmg.sh "$binary_check" ''
printf '%s\n' "$binary_check" >> "$case_dir/scripts/build-dmg.sh"
run_check "$checkdocs"
expect "or come after Apple has been sent the app" 1 "$dmg_wrong"

fresh_copy dmg-other-app
replace scripts/build-dmg.sh "$binary_check" "$binary_check
APP=\"\$DIST_DIR/another.app\""
run_check "$checkdocs"
expect "or look at another app than the one that is sent" 1 "$dmg_wrong"

fresh_copy dmg-goes-on
replace scripts/build-dmg.sh "
set -euo pipefail
" "
set -uo pipefail
"
run_check "$checkdocs"
expect "or run in a script that goes on after a failure" 1 "$dmg_wrong"

fresh_copy dmg-goes-on-later
replace scripts/build-dmg.sh "$binary_check" "set +e
$binary_check"
run_check "$checkdocs"
expect "also when it was told to only just before" 1 "$dmg_wrong"

fresh_copy gate-body
perl -0pi -e 's/state\.allowsUpdateInstall && !isFinishingFailedTake/state.allowsUpdateInstall \&\& !isFinishingFailedTake \&\& !stemRunnerBusy/' "$case_dir/HomeRec/HomeRec/RecorderViewModel.swift"
run_check "$checkdocs"
expect "a stems term in allowsProcessTermination fails" 1 "termination or update-install members refer to stems"

# --- fixtures and weights ----------------------------------------------------
fresh_copy audio
printf 'RIFF' > "$case_dir/HomeRec/HomeRecTests/Fixtures/Stems/take.WAV"
stage
run_check "$checkdocs"
expect "a tracked audio file fails" 1 "HomeRec/HomeRecTests/Fixtures/Stems/take.WAV"

fresh_copy musdb
printf 'x' > "$case_dir/docs/MUSDB18-notes.md"
stage
run_check "$checkdocs"
expect "a tracked MUSDB path fails" 1 "Tracked paths mention MUSDB"

fresh_copy mlpackage
mkdir -p "$case_dir/HomeRec/HomeRecTests/Fixtures/Stems/m.mlpackage/Data"
printf 'x' > "$case_dir/HomeRec/HomeRecTests/Fixtures/Stems/m.mlpackage/Data/weight.bin"
stage
run_check "$checkdocs"
expect "a tracked .mlpackage fails, even in the fixtures folder" 1 "Tracked Core ML models"

fresh_copy mlmodel
printf 'x' > "$case_dir/tools/stems/htdemucs.mlmodel"
stage
run_check "$checkdocs"
expect "a tracked .mlmodel fails" 1 "tools/stems/htdemucs.mlmodel"

fresh_copy aar-outside
printf 'x' > "$case_dir/HomeRec/HomeRec/standin.aar"
stage
run_check "$checkdocs"
expect "an .aar outside the fixtures folder fails" 1 "Tracked .aar outside"

fresh_copy fixtures-too-big
head -c 4200000 /dev/zero > "$case_dir/HomeRec/HomeRecTests/Fixtures/Stems/big.aar"
stage
run_check "$checkdocs"
expect "a fixtures folder over 4 MiB fails" 1 "over the 4 MiB limit"

fresh_copy untracked-model
mkdir -p "$case_dir/.claude/stems/htdemucs.mlpackage"
head -c 5000000 /dev/zero > "$case_dir/.claude/stems/htdemucs.mlpackage/weight.bin"
printf 'RIFF' > "$case_dir/.claude/stems/mix.wav"
stage
run_check "$checkdocs"
expect "an ignored local model and audio are not tracked, so pass" 0 "No tracked Core ML models"

# --- blocking waits ----------------------------------------------------------
fresh_copy semaphore
printf 'import Foundation\nlet s = DispatchSemaphore(value: 0)\n' > "$case_dir/HomeRec/HomeRec/Stems/Seeded.swift"
run_check "$checkdocs"
expect "DispatchSemaphore in stems code fails" 1 "Seeded.swift:2:let s = DispatchSemaphore(value: 0)"

fresh_copy group-wait
printf 'import Foundation\nfunc f(_ g: DispatchGroup) { _ = g.wait(timeout: .now()) }\n' > "$case_dir/HomeRec/HomeRec/Stems/Seeded.swift"
run_check "$checkdocs"
expect "a group's .wait( in stems code fails" 1 "Blocking waits in stems code"

fresh_copy awaited-wait
printf 'enum Step { case wait(Int) }\nfunc f(_ g: Gate) async { await g.wait()\n  let s: Step = .wait(2) }\n' > "$case_dir/HomeRec/HomeRec/Stems/Seeded.swift"
run_check "$checkdocs"
expect "an awaited wait and enum cases pass" 0 "No semaphores, sleeps or blocking waits"

# --- hidden disk access --------------------------------------------------------
# hidden_io NAME CODE: seeds a stems file with CODE and runs the check.
hidden_io() {
  fresh_copy "$1"
  printf 'import Foundation\n%s\n' "$2" > "$case_dir/HomeRec/HomeRec/Stems/Seeded.swift"
  run_check "$checkdocs"
}
hidden_ok="No URL is built or tidied by asking the disk"

hidden_io bare-file-url 'let u = URL(fileURLWithPath: "/a")'
expect "URL(fileURLWithPath:) without isDirectory: fails" 1 'Seeded.swift:2: URL(fileURLWithPath: "/a")'

hidden_io nested-file-url 'let u = URL(fileURLWithPath: p(q, isDirectory: true))'
expect "a nested call's isDirectory: does not count" 1 "Seeded.swift:2: URL(fileURLWithPath: p(q, isDirectory: true))"

hidden_io bare-component 'let u = root
    .appendingPathComponent(name(1))'
expect "appendingPathComponent(_:) without isDirectory: fails" 1 "Seeded.swift:3: .appendingPathComponent(name(1))"

hidden_io standardized 'let p = url.standardizedFileURL.path'
expect "standardizedFileURL fails" 1 "Seeded.swift:2: .standardizedFileURL"

hidden_io symlinks 'let p = url.resolvingSymlinksInPath().path'
expect "resolvingSymlinksInPath fails" 1 "Seeded.swift:2: .resolvingSymlinksInPath"

hidden_io told '// A URL(fileURLWithPath: "/a") in a comment, and .standardizedFileURL.
let a = URL(
    fileURLWithPath: path(of: b),
    isDirectory: false
)
let c = a.appendingPathComponent("x", isDirectory: true) // not a.standardizedFileURL
let d = (a.path as NSString).appendingPathComponent("x")'
expect "told what it is, commented out, or only joining text, it passes" 0 "$hidden_ok"

fresh_copy hidden-io-unsearchable
mkdir -p "$case_dir/bin" && printf '#!/bin/sh\nexit 127\n' > "$case_dir/bin/perl" && chmod +x "$case_dir/bin/perl"
PATH="$case_dir/bin:$PATH" run_check "$checkdocs"
expect "a search that can't run fails" 1 "Could not search HomeRec/HomeRec/Stems/ for hidden disk access" "$hidden_ok"

# --- --release and the live Privacy page -------------------------------------
release=("$checkdocs" --release 0.0.0 "$work/none.dmg")

fresh_copy release-dark
HOME_REC_PRIVACY_URL="http://127.0.0.1:9/privacy" run_check "${release[@]}"
expect "--release while dark does not fetch" any "• Stems is dark: the live Privacy page is not checked" "Could not fetch"

fresh_copy docs-mode-shipping
flip_on
HOME_REC_PRIVACY_URL="http://127.0.0.1:9/privacy" run_check "$checkdocs"
expect "default mode never fetches" 0 "• The live Privacy page is checked only with --release" "Could not fetch"

fresh_copy release-unreachable
flip_on
HOME_REC_PRIVACY_URL="http://127.0.0.1:9/privacy" run_check "${release[@]}"
expect "--release fails closed when the fetch fails" 1 "✗ Could not fetch http://127.0.0.1:9/privacy"

fresh_copy release-non-https-override
flip_on
HOME_REC_CHECK_DOCS_HARNESS= HOME_REC_PRIVACY_URL="file://$work/new.html" run_check "${release[@]}"
expect "--release refuses a non-HTTPS override outside the harness" 1 \
  "✗ HOME_REC_PRIVACY_URL is file://$work/new.html, not an https:// URL" "✓ Privacy page"

fresh_copy release-https-override
flip_on
HOME_REC_CHECK_DOCS_HARNESS= HOME_REC_PRIVACY_URL="https://127.0.0.1:9/privacy" run_check "${release[@]}"
expect "--release accepts an https:// override outside the harness, and still fails closed" 1 \
  "✗ Could not fetch https://127.0.0.1:9/privacy" "not an https:// URL"

fresh_copy release-missing-file
flip_on
HOME_REC_PRIVACY_URL="file://$work/no-such-page.html" run_check "${release[@]}"
expect "--release fails closed on a missing page" 1 "✗ Could not fetch file://"

printf '<p>The app makes one kind of network request.</p>\n' > "$work/old.html"
fresh_copy release-old-page
flip_on
HOME_REC_PRIVACY_URL="file://$work/old.html" run_check "${release[@]}"
expect "--release fails when the page lacks the marker" 1 "✗ Privacy page file://$work/old.html lacks \"only if you turn on Stems\"" "✓ Privacy page"

printf '<p>Only if you turn on <strong>Stems</strong>\n and press Download. Also: one kind of network request.</p>\n' > "$work/both.html"
fresh_copy release-both
flip_on
HOME_REC_PRIVACY_URL="file://$work/both.html" run_check "${release[@]}"
expect "--release fails when the page keeps the old claim" 1 "✗ Privacy page file://$work/both.html still says" "✓ Privacy page"

printf '<p>Two kinds of network request: updates, and only if you turn on <strong>Stems</strong>\n and press Download, the model.</p>\n' > "$work/new.html"
fresh_copy release-new-page
flip_on
HOME_REC_PRIVACY_URL="file://$work/new.html" run_check "${release[@]}"
expect "--release accepts a page that discloses the download" any "✓ Privacy page file://$work/new.html discloses the model download" "Privacy page file://$work/new.html lacks"

# --- what has shipped, against the last release --------------------------------
# released NAME [with-the-model]: a copy whose last release, v9.8.0, had Stems off
# or offered the model, and a commit after it.
released() {
  fresh_copy "$1"
  commit "before Stems"
  [ "$#" -eq 1 ] || { flip_on; commit "switch Stems on"; }
  in_case tag v9.8.0
  in_case remote add origin .
  printf 'More.\n' > "$case_dir/docs/seeded.md"
  commit "work after it"
}
in_case() { git -C "$case_dir" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c tag.gpgsign=false "$@"; }
commit() { stage; in_case commit -qm "$1"; }

candidate=("$checkdocs" --candidate 0.0.0 "$work/none.dmg")
kept="✓ The list of shipped models still has all that v9.8.0 had"
lost="✗ The list of shipped models is not what v9.8.0 had"

released shipped-kept with-the-model
run_check "${candidate[@]}"
expect "a list that still has the last release's line is fine" any "$kept" "$lost"

released shipped-first
flip_on
commit "switch Stems on"
run_check "${candidate[@]}"
expect "so is the first line, after a release without one" any "$kept: 0 models" "$lost"

released shipped-reverted with-the-model
in_case revert --no-edit v9.8.0 > /dev/null
run_check "$checkdocs"
expect "after a release, reverting the switch-on commit leaves a tree that looks right" 0 "✓ StemsFeature.isShipping is false" "✗"
run_check "${candidate[@]}"
expect "reverting the switch-on commit after a release fails" 1 "$lost"
expect "and names the model" 1 "      test-model@1.0.0 is gone"
expect "and asks first whether that release was ever published" 1 "    If v9.8.0 was tagged but never published, not even for an hour, delete its tag."
expect "and what to do" 1 "revert that revert"
run_check "${release[@]}"
expect "with --release as well" 1 "$lost"

released shipped-changed with-the-model
replace "$shipped_list" "bytes: 48000000" "bytes: 48000001"
run_check "${candidate[@]}"
expect "a line that was changed fails, and says what was changed" 1 "      test-model@1.0.0 had bytes 48000000"

released shipped-added with-the-model
replace "$shipped_list" "        ShippedModel(id: \"test-model\"" "        ShippedModel(id: \"next\", version: \"1.0.0\", contract: \"c\", terms: \"t\", termsAddress: \"a\",
                     termsHash: \"2\", address: \"b\", bytes: 48_000_000, sha256: \"c\"),
        ShippedModel(id: \"test-model\""
replace "$shipped_list" "bytes: 48000000, //" "bytes: 48_000_000, //"
run_check "${candidate[@]}"
expect "a new line, or the same number written another way, is no change" any "$kept: 1 model" "$lost"

# The release that is being made is tagged before --release runs.
released shipped-tagged with-the-model
replace "$shipped_list" "$one_shipped" "$empty_list"
commit "Revert the switch-on commit"
in_case tag v9.9.0
run_check "${release[@]}"
expect "a tag on this very commit is not the last release" 1 "$lost"

released shipped-elsewhere
in_case checkout -q -b another
flip_on
commit "a release from another branch"
in_case tag v9.9.0
in_case checkout -q -
run_check "${candidate[@]}"
expect "nor is one on another branch" any "$kept" "$lost"

run_check "${release[@]}"
expect "a published tag on another branch is ignored too" any "$kept" "$lost"

# Freeze the remote before changing the local tags. The commit remains reachable.
released published-history with-the-model
in_case tag -a v9.8.1 -m "published release" HEAD^
git clone -q --bare "$case_dir" "$work/published.git" || exit 2
in_case remote set-url origin "$work/published.git"
run_check "${release[@]}"
expect "an annotated tag is compared by commit" any "✓ The list of shipped models still has all that v9.8.1 had"
in_case tag -d v9.8.1 >/dev/null
run_check "${release[@]}"
expect "an older local tag cannot hide a missing newer tag" 1 "local v9.8.1 is missing or differs from origin" "$kept"
in_case tag v9.8.1 HEAD
run_check "${release[@]}"
expect "a local tag at a different commit also stops publication" 1 "local v9.8.1 is missing or differs from origin" "$kept"

released shipped-not-in-the-tag
in_case checkout -q v9.8.0
rm "$case_dir/$shipped_list"
commit "before there was a list"
in_case tag v9.8.1
cp "$start/$shipped_list" "$case_dir/$shipped_list"
commit "the list"
run_check "${candidate[@]}"
expect "a release from before the list had no models" any "✓ The list of shipped models still has all that v9.8.1 had: 0 models" "✗ The list"

released shipped-moved with-the-model
in_case mv "$shipped_list" HomeRec/HomeRecTests/ShippedModels.swift
commit "move the list"
in_case tag v9.8.1
in_case mv HomeRec/HomeRecTests/ShippedModels.swift "$shipped_list"
replace "$shipped_list" "$one_shipped" "$empty_list"
commit "move it back, without the line"
run_check "${candidate[@]}"
expect "the list is found where the last release had it" 1 "✗ The list of shipped models is not what v9.8.1 had"

fresh_copy shipped-no-tags
commit "no release"
run_check "${candidate[@]}"
expect "without the tags of the releases there is nothing to compare with, so it fails" 1 \
  "✗ Could not read the last release's tag" "✓ The list of shipped models"
run_check "$checkdocs"
expect "but not in the normal run, which has no tags in CI" 0 \
  "• The list of shipped models is compared with the last release only for a release" "✗"

released shipped-unreadable with-the-model
replace "$shipped_list" "bytes: 48000000" "bytes: 48 * megabyte"
run_check "${candidate[@]}"
expect "a list that can't be read fails" 1 "✗ Could not read the list of shipped models" "$kept"

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]

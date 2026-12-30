#!/usr/bin/env bash
#
# Verify that what the docs claim is still true.
#
# Every stale entry in the old CLAUDE.md tech-debt table was detectable by a
# grep — the table described a deleted file as a live hazard for months. Writing
# things down more carefully does not fix that; *checking* them does.
#
# Run before a release (it is a step in docs/manual-acceptance.md), or from a
# SessionStart hook. Exits non-zero when reality and the docs disagree.
#
# Two of its inputs are not part of this public repository: CLAUDE.md and
# private/tech-debt.md are both gitignored. Every check that reads one of them
# is skipped, with a printed note, when the file is absent, so CI can run the
# public checks on a clean checkout (BL-160).
#
# Be clear about what that CI run is worth. On a clean checkout the script can
# only check what is public: the code invariants that need no doc to compare
# against (sandbox off, the .screen handler, the version settings, the
# nonisolated encoders, the menu's statics), the rot guards against README.md, the Stems
# disclosure guards (all public; the live Privacy page only with --release),
# and the release evidence in README.md and docs/manual-acceptance.md.
# Everything it verifies against CLAUDE.md or private/tech-debt.md is verified
# only where those files exist — on the maintainer's machine. A green CI run
# says nothing about them.

set -uo pipefail

mode=docs
if [ "$#" -eq 3 ] && [[ "$1" = --candidate || "$1" = --release ]]; then
  mode="${1#--}"
  requested_version="$2"
  dmg="$3"
elif [ "$#" -ne 0 ]; then
  echo "Usage: $0 [{--candidate|--release} VERSION DMG]" >&2
  exit 2
fi

# Resolve relative artifact paths against the caller's working directory.
if [ "$mode" != docs ]; then
  case "$dmg" in
    /*) ;;
    *) dmg="$PWD/$dmg" ;;
  esac
fi
cd "$(dirname "$0")/.." || exit 1

fail=0
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1"; fail=1; }
note() { printf '  \033[33m•\033[0m %s\n' "$1"; }

echo "Checking documented facts against the codebase…"
echo

# --- CLAUDE.md constraints that are mechanically checkable -------------------
echo "CLAUDE.md constraints:"

grep -q 'ENABLE_APP_SANDBOX = NO' HomeRec/HomeRec.xcodeproj/project.pbxproj \
  && ok "App Sandbox is disabled (constraint 1)" \
  || bad "App Sandbox is NOT disabled — audio capture will silently break (constraint 1)"

grep -q 'type: .screen' HomeRec/HomeRec/ScreenCaptureAudioManager.swift \
  && ok "Dummy .screen output handler present (constraint 2)" \
  || bad "The .screen output handler is gone — startCapture() will throw (constraint 2)"

target=$(grep -m1 'MACOSX_DEPLOYMENT_TARGET' HomeRec/HomeRec.xcodeproj/project.pbxproj | tr -dc '0-9.')
if [ ! -f CLAUDE.md ]; then
  note "CLAUDE.md not present — skipping the deployment-target match (constraint 4)"
elif grep -q "Minimum deployment: macOS ${target%.}" CLAUDE.md \
   || grep -q "macOS ${target%.}" CLAUDE.md; then
  ok "Deployment target ${target%.} matches CLAUDE.md (constraint 4)"
else
  bad "project.pbxproj says ${target%.} but CLAUDE.md disagrees (constraint 4)"
fi

# The build script reads the first marketing version. Detect a missed bump in
# any of the project or target configurations before that value can mask it.
project_setting() {
  awk -v key="$1" '
    $1 == key {
      count++
      if ($2 != "=" || NF != 3 || !sub(/;$/, "", $3)) invalid = 1
      if ($3 ~ /^"[^"]*"$/) gsub(/"/, "", $3)
      if (count > 1 && "setting:" value != "setting:" $3) invalid = 1
      value = $3
    }
    END {
      if (count != 6 || invalid) exit 1
      print value
    }
  ' HomeRec/HomeRec.xcodeproj/project.pbxproj
}

if VERSION=$(project_setting MARKETING_VERSION) && [[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){2}$ ]]; then
  ok "All six MARKETING_VERSION settings agree on $VERSION"
else
  bad "Expected six identical MARKETING_VERSION settings in major.minor.patch form"
  VERSION=
fi
if BUILD_VERSION=$(project_setting CURRENT_PROJECT_VERSION) && [[ "$BUILD_VERSION" =~ ^[0-9]+$ ]]; then
  ok "All six CURRENT_PROJECT_VERSION settings agree on $BUILD_VERSION"
else
  bad "Expected six identical numeric CURRENT_PROJECT_VERSION settings"
fi

# The shipped app and a Debug build must never share a bundle ID (BL-188). macOS
# keys a privacy grant on the bundle ID plus the signature, so a Debug build with
# the shipped ID can replace the shipped app's Screen Recording entry. The reverse
# mistake is worse: a Release build carrying the Debug ID would ship as a different
# app, and no installed copy would recognise it as its update. In the project file
# a configuration's name comes at the END of its block, which is how this was once
# edited the wrong way round.
app_bundle_ids=$(awk '
  /isa = XCBuildConfiguration;/ { id = ""; app = 0 }
  /CODE_SIGN_ENTITLEMENTS = HomeRec.entitlements;/ { app = 1 }
  $1 == "PRODUCT_BUNDLE_IDENTIFIER" { id = $3; sub(/;$/, "", id) }
  $1 == "name" && app { n = $3; sub(/;$/, "", n); print n "=" id; app = 0 }
' HomeRec/HomeRec.xcodeproj/project.pbxproj | sort | tr '\n' ' ')
if [ "$app_bundle_ids" = "Debug=com.mdebritto.HomeRec.debug Release=com.mdebritto.HomeRec " ]; then
  ok "Debug builds as com.mdebritto.HomeRec.debug; Release keeps the shipped bundle ID (BL-188)"
else
  bad "App bundle IDs must be Debug=com.mdebritto.HomeRec.debug and Release=com.mdebritto.HomeRec; found: ${app_bundle_ids:-none}"
fi

# The same split for the name a person sees. A Debug copy called "Home Rec" is
# indistinguishable from the shipped app in System Settings, the permission
# prompt, Spotlight and the Dock, which is how someone ends up granting the
# installed app to fix a window that belonged to a Debug build. Same awk, same
# end-of-block caveat.
app_display_names=$(awk '
  /isa = XCBuildConfiguration;/ { dn = ""; app = 0 }
  /CODE_SIGN_ENTITLEMENTS = HomeRec.entitlements;/ { app = 1 }
  $1 == "INFOPLIST_KEY_CFBundleDisplayName" { dn = $0; sub(/^[^"]*"/, "", dn); sub(/";[[:space:]]*$/, "", dn) }
  $1 == "name" && app { n = $3; sub(/;$/, "", n); print n "=" dn; app = 0 }
' HomeRec/HomeRec.xcodeproj/project.pbxproj | sort | tr '\n' '|')
if [ "$app_display_names" = "Debug=Home Rec Debug|Release=Home Rec|" ]; then
  ok "Debug builds are named \"Home Rec Debug\"; Release keeps \"Home Rec\" (BL-188)"
else
  bad "App display names must be Debug=\"Home Rec Debug\" and Release=\"Home Rec\"; found: ${app_display_names:-none}"
fi

# The audio hot path must stay off the main actor. This is the class of bug that
# was reintroduced into the very file written to fix it.
unannotated=0
for f in WAVWriter M4AEncoder FLACEncoder AudioFormatNormalizer; do
  path="HomeRec/HomeRec/$f.swift"
  [ -f "$path" ] || continue
  grep -qE "^nonisolated (final )?class $f" "$path" || { bad "$f is not declared nonisolated (constraint 3)"; unannotated=1; }
done
[ "$unannotated" -eq 0 ] && ok "Audio-path encoders are all nonisolated (constraint 3)"

# A failed write must be reported, never fatal (BL-191). FileHandle's
# nonthrowing write(_:) signals a full disk or a vanished volume by raising an
# Objective-C exception that Swift cannot catch, so one such call anywhere in
# the app is a crash waiting for the wrong moment. A unit test cannot fill a
# disk, so this grep is the guard. Any `.write(` whose first argument has no
# label is that call. The allow-list is by label: write(contentsOf:) is
# FileHandle's throwing form, write(from:) is AVAudioFile's, and write(to:) is
# Data's and String's. All three throw.
nonthrowing_writes=$(grep -rnE '\.write\(' HomeRec/HomeRec --include='*.swift' \
  | grep -vE '\.write\((contentsOf|from|to):')
if [ -z "$nonthrowing_writes" ]; then
  ok "No nonthrowing FileHandle.write(_:) in the app target (BL-191)"
else
  bad "Nonthrowing FileHandle.write(_:) in the app target; use try write(contentsOf:) (BL-191):"
  printf '%s\n' "$nonthrowing_writes" | sed 's/^/      /'
fi

# For awk: code(LINE) is LINE without the comment at its end. A line where a "//"
# might be something else is given back whole, so that no code is ever dropped:
# the worst that can happen is a false alarm.
awk_code='
  function code(line,  i, c, quoted) {
    if (line ~ /\\\(|"""|#"|\/\*|\*\//) return line
    for (i = 1; i <= length(line); i++) {
      c = substr(line, i, 1)
      if (quoted) { if (c == "\\") i++; else if (c == "\"") quoted = 0 }
      else if (c == "\"") quoted = 1
      else if (substr(line, i, 2) == "//" && (i == 1 || substr(line, i - 1, 1) ~ /[ \t]/)) return substr(line, 1, i - 1)
    }
    return line
  }
'

# The ••• menu keeps five closures in mutable statics, which any code can set and
# no test can isolate (TD-010). A new row takes what it needs as a parameter, as
# the Stems row does, so there must never be a sixth. An extension may add one
# from another file, so every file that declares or extends the menu is counted.
# A computed one keeps nothing and isn't counted; one with an observer is stored.
menu_statics_limit=5
menu_files=()
while IFS= read -r f; do menu_files+=("$f"); done < <(
  grep -rlE --include='*.swift' '^[^/]*(enum|extension) OverflowMenu([^A-Za-z0-9_]|$)' HomeRec/HomeRec | sort)
menu_statics=
if [ "${#menu_files[@]}" -eq 0 ]; then
  bad "No file declares OverflowMenu, so its mutable statics cannot be counted (TD-010)"
else
  menu_static_lines=$(awk "$awk_code"'
    BEGIN { declares = "(static|class)[ \t]+([a-z]+(\\([a-z]+\\))?[ \t]+)*var[ \t]" }
    FNR == 1 { opened = "" }
    { line = code($0) }
    line ~ /^[ \t]*(\/\/.*)?$/ { next }
    # The first line inside a brace that ended the line before.
    opened != "" { if (line ~ /didSet|willSet|\/\*/) print opened; opened = "" }
    line ~ declares {
      here = FILENAME ":" FNR ":" $0
      brace = index(line, "{"); equals = index(line, "=")
      inside = substr(line, brace + 1)
      if (!brace || (equals && equals < brace) || inside ~ /didSet|willSet/ || inside ~ declares) print here
      else if (inside ~ /^[ \t]*$/) opened = here
    }
  ' "${menu_files[@]}")
  menu_statics=$(printf '%s' "$menu_static_lines" | grep -c .)
  if [ "$menu_statics" -le "$menu_statics_limit" ]; then
    ok "OverflowMenu has $menu_statics mutable statics (at most $menu_statics_limit, TD-010)"
  else
    bad "OverflowMenu has $menu_statics mutable statics, over the $menu_statics_limit of TD-010; pass the new one as a parameter instead:"
    printf '%s\n' "$menu_static_lines" | sed 's/^/      /'
  fi
fi

echo

# --- private/tech-debt.md (skipped if absent) --------------------------------
if [ ! -f private/tech-debt.md ]; then
  echo "private/tech-debt.md: not present — skipping tech-debt checks"
  echo
else
echo "private/tech-debt.md:"

# Counted above, where a missing private file doesn't skip it.
if [ "$menu_statics" = 0 ]; then
  bad "TD-010 appears FIXED — remove it from private/tech-debt.md"
else
  note "TD-010 still open: ${menu_statics:-an unknown number of} mutable statics in OverflowMenu"
fi

fi

echo

# --- things the docs must NOT claim any more ---------------------------------
echo "Rot guards:"

# Every doc that names source files, not just CLAUDE.md. The README carried
# `DebugLogger.swift` in its project tree for months while this guard reported
# "no references to deleted DebugLogger.swift" — it was only ever looking at one
# file. A guard that checks a subset of the places a claim can rot is worse than
# none, because it reports success — so a doc that is absent is named as
# skipped, never silently passed over.
GHOST_DOCS="README.md"
if [ -f CLAUDE.md ]; then
  GHOST_DOCS="CLAUDE.md $GHOST_DOCS"
else
  note "CLAUDE.md not present — ghost-file checks cover README.md only"
fi

for ghost in DebugLogger.swift WaveformView.swift ShelfMenu.swift; do
  if [ -f "HomeRec/HomeRec/$ghost" ]; then
    note "$ghost exists"
    continue
  fi
  found=""
  for doc in $GHOST_DOCS; do
    grep -q "$ghost" "$doc" 2>/dev/null && found="$found $doc"
  done
  if [ -n "$found" ]; then
    bad "$ghost does not exist, but is still referenced in:$found"
  else
    ok "No references to deleted $ghost"
  fi
done

n=$(grep -rc 'NSLog' HomeRec/HomeRec/ --include='*.swift' 2>/dev/null | awk -F: '{s+=$2} END {print s+0}')
[ "$n" -eq 0 ] \
  && ok "No NSLog calls (the old TD-004 is genuinely gone)" \
  || note "$n NSLog call(s) — migrate to Log.*"

if [ ! -f CLAUDE.md ]; then
  note "CLAUDE.md not present — skipping its line-count check"
else
  lines=$(wc -l < CLAUDE.md)
  [ "$lines" -le 200 ] \
    && ok "CLAUDE.md is $lines lines (target: under 200)" \
    || bad "CLAUDE.md is $lines lines — over the 200-line target, which reduces instruction adherence"
fi

echo

# --- Stems disclosure (BL-189) -----------------------------------------------
# Stem separation merges to main dark, behind one compile-time constant, so a
# release cut at any moment ships none of it and the docs stay true unchanged.
# Turning it on is one commit that must change the README, NOTICE, Credits and
# CHANGELOG with it. A pairing kept by memory is the kind that broke in BL-179,
# so these checks make it mechanical in both directions: a dark build whose
# docs already describe the model download is as wrong as a shipping build
# whose docs deny it.
#
# The rules the feature brings to the whole repo live here too — the copy it
# may never use, the one file allowed to reach the network, what may be
# committed, no blocking waits in its code — so each has exactly one list.
echo "Stems disclosure:"

stems_feature=HomeRec/HomeRec/Stems/StemsFeature.swift
stems_downloader=HomeRec/HomeRec/Stems/ModelDownloader.swift
stems_fixtures=HomeRec/HomeRecTests/Fixtures/Stems
stems_credits=HomeRec/HomeRec/Credits.rtf
stems_catalog=HomeRec/HomeRec/Stems/ModelCatalog.swift
stems_shipped=HomeRec/HomeRecTests/Stems/ShippedModels.swift
stems_old_claim="one kind of network request"
stems_marker="only if you turn on Stems"
# NOTICE's line for the separation model, which the About panel's Credits must
# repeat once Stems ships. Its wording follows the model's licence decision, so
# the commit that flips isShipping sets it; while it is empty, a flip fails.
stems_model_line=""

# What the documents say only while Stems is off, as "document|sentence", with single
# spaces. Each must be there while Stems is off and gone once a release offers a
# model. Reword one there and here in the same commit: this check then fails at
# once, and not silently on the day Stems is switched on.
stems_off_sentences=(
  'README.md|Omit `-only-testing:HomeRecTests` to include UI launch tests'
  'docs/manual-acceptance.md|Stems (switched off in released builds)'
  'docs/manual-acceptance.md|A released build has none of it, and needs only the check that nothing of it shows'
  'docs/manual-acceptance.md|Until a released build offers a model, use the Debug app'
  'docs/manual-acceptance.md|**The Debug app** has Stems only when it is started with the command'
  'docs/stems-dev.md|Stem separation is not shipped'
  'docs/stems-dev.md|No released build offers a model yet'
  'docs/design-system.md|(they ship switched off)'
  'docs/distribution/releasing.md|Stems is switched off in released builds.'
)

# Docs wrap lines wherever an editor put them; compare on single spaces.
flat() { tr -s '[:space:]' ' ' < "$1"; }

# Read the declaration, never a comment quoting it, and insist on exactly one
# in the expected form. A rename or a second declaration must stop the guards
# that depend on the flag loudly — guessing "false" would pass a shipping build
# whose docs still deny the download.
stems_flag=
if [ ! -f "$stems_feature" ]; then
  bad "$stems_feature is missing; the Stems flag cannot be read"
else
  flag_decls=$(grep -E 'static[[:space:]]+(let|var)[[:space:]]+isShipping([^A-Za-z0-9_]|$)' "$stems_feature" \
    | grep -vE '^[[:space:]]*//')
  flag_re='^[[:space:]]*static let isShipping[[:space:]]*=[[:space:]]*(true|false)[[:space:]]*$'
  if [ "$(printf '%s' "$flag_decls" | grep -c .)" -eq 1 ] && [[ "$flag_decls" =~ $flag_re ]]; then
    stems_flag=${BASH_REMATCH[1]}
    ok "StemsFeature.isShipping is $stems_flag"
  else
    bad "Could not read one \`static let isShipping = true|false\` line from $stems_feature; the flag checks below are not run"
  fi
fi

# What the catalog offers and what it withdraws, one line each. Read while Stems is
# dark too, so that a catalog this can't read is found by whoever wrote it, and not
# on the day of the flip.
catalog_pinned=
catalog_withdrawn=
if catalog_lines=$(perl scripts/stems/read-catalog.pl "$stems_catalog" 2>&1); then
  catalog_pinned=$(grep -c '^entry' <<< "$catalog_lines")
  catalog_withdrawn=$(grep -c '^withdrawn' <<< "$catalog_lines")
  ok "ModelCatalog.shipped can be read: $catalog_pinned pinned, $catalog_withdrawn withdrawn"
else
  bad "Could not read ModelCatalog.shipped: $catalog_lines"
fi

# What releases have offered, against the last one. ShippedModelsTests holds the
# catalog to that list, but nothing in the working tree can hold the list: the
# commit that switches Stems on also adds the first line, so reverting it takes both
# away and every other check passes. The app that came of it would leave the model
# on people's Macs for good. Only the release's tag still knows.
#
# A local checkout may have only some tags. For publication, start from
# origin's tags in version order, resolving annotated tags to their commits.
# A known commit on another branch is irrelevant. An unknown one may be the
# release we need, so do not silently fall back to something older.
last_published_release() {
  local refs tags head commit tag
  if [ "$(git rev-parse --is-shallow-repository)" != false ]; then
    echo "release history is incomplete; run git fetch --unshallow --tags origin"
    return 1
  fi
  head=$(git rev-parse HEAD) || return 1
  refs=$(git ls-remote --tags --sort=-version:refname origin 'refs/tags/v*') || {
    echo "could not read the version tags on origin"; return 1
  }
  tags=$(awk '
    /\^\{\}$/ { sub(/\^\{\}$/, "", $2); peeled[$2] = $1; next }
    { tags[++n] = $2; direct[$2] = $1 }
    END {
      for (i = 1; i <= n; i++) {
        tag = tags[i]
        print (tag in peeled ? peeled[tag] : direct[tag]), substr(tag, 11)
      }
    }' <<< "$refs") || return 1
  while read -r commit tag; do
    [ -n "$commit" ] && [ "$commit" != "$head" ] || continue
    git merge-base --is-ancestor "$commit" HEAD 2>/dev/null || {
      [ "$?" -eq 1 ] && continue
      echo "missing history for $tag; run git fetch --tags origin"; return 1
    }
    if [ "$(git rev-parse --verify "refs/tags/$tag^{commit}" 2>/dev/null)" != "$commit" ]; then
      echo "local $tag is missing or differs from origin; run git fetch --tags origin and check the tag"
      return 1
    fi
    echo "$tag"
    return 0
  done <<< "$tags"
  echo "no earlier version tag on origin"
  return 1
}

# last_release: the newest version tag before this commit. The release being made
# is tagged before --release runs, so a tag on this very commit doesn't count.
last_release() {
  local tags
  if [ "$mode" = release ]; then last_published_release; return; fi
  tags=$(git tag --list 'v*' --merged HEAD --no-contains HEAD --sort=-version:refname 2>&1) || { echo "$tags"; return 1; }
  [ -n "$tags" ] || { echo "there is none before this commit; run git fetch --tags"; return 1; }
  head -1 <<< "$tags"
}

# shipped_in TAG: the values in the list as TAG has it. None if it has no list yet.
shipped_in() {
  local files path source
  files=$(git ls-tree -r --name-only "$1" 2>&1) || { echo "$files"; return 1; }
  path=$(grep -E '(^|/)ShippedModels\.swift$' <<< "$files") || return 0
  source=$(git show "$1:$path" 2>&1) || { echo "$source"; return 1; }
  perl scripts/stems/read-catalog.pl --shipped - <<< "$source" 2>&1
}

if [ "$mode" = docs ]; then
  note "The list of shipped models is compared with the last release only for a release"
elif ! last_tag=$(last_release); then
  bad "Could not read the last release's tag, so what it offered is unknown: $last_tag"
elif ! shipped_then=$(shipped_in "refs/tags/$last_tag"); then
  bad "Could not read the list of shipped models in $last_tag: $shipped_then"
elif ! shipped_now=$(perl scripts/stems/read-catalog.pl --shipped "$stems_shipped" 2>&1); then
  bad "Could not read the list of shipped models: $shipped_now"
else
  shipped_lost=$(awk -F '\t' '
    NR == FNR { now[$0] = 1; listed[$2] = 1; next }
    $0 == "" || $0 in now { next }
    $2 in listed { print $2 " had " $3 " " $4; next }
    !gone[$2]++ { print $2 " is gone" }
  ' <(printf '%s\n' "$shipped_now") <(printf '%s\n' "$shipped_then"))
  if [ -z "$shipped_lost" ]; then
    models=$(cut -f2 <<< "$shipped_then" | sort -u | grep -c .)
    [ "$models" = 1 ] && models="1 model" || models="$models models"
    ok "The list of shipped models still has all that $last_tag had: $models"
  else
    bad "The list of shipped models is not what $last_tag had ($stems_shipped):"
    printf '%s\n' "$shipped_lost" | sed 's/^/      /'
    echo "    If $last_tag was tagged but never published, not even for an hour, delete its tag."
    echo "    Otherwise people may have the model, so put its line back as it was. If the commit that switched"
    echo "    Stems on was reverted, revert that revert: with Stems off the app never deletes the"
    echo "    model. How to withdraw it: \"Turning Stems back\" in docs/distribution/releasing.md."
  fi
fi

# 1. Banned copy. The feature splits a person's own recordings. Copy that
# sells it as stripping vocals out of other people's music, or names the
# services that music comes from, invites exactly the use the guardrails rule
# out. One list for every file a user reads; no allowlist, because there were
# no hits when it was added.
stems_banned_copy=(
  karaoke acapella "a cappella" "remove vocals" "vocal remover" instrumental
  "any song" Spotify "Apple Music" YouTube SoundCloud Tidal Deezer
)
banned_args=()
for phrase in "${stems_banned_copy[@]}"; do banned_args+=(-e "$phrase"); done
copy_files=(README.md CHANGELOG.md)
while IFS= read -r f; do
  copy_files+=("$f")
done < <(git -c core.quotePath=false ls-files -- '*.strings' '*.xcstrings' 2>/dev/null)
banned_hits=$(
  grep -rHniF --include='*.swift' "${banned_args[@]}" HomeRec/HomeRec
  grep -HniF "${banned_args[@]}" "${copy_files[@]}"
)
if [ -z "$banned_hits" ]; then
  ok "No banned Stems copy in the app's Swift, README, CHANGELOG or strings files"
else
  bad "Banned Stems copy (karaoke, vocal removal, streaming services…):"
  printf '%s\n' "$banned_hits" | sed 's/^/      /'
fi

# The words of the first Stems design. A test can only look at the constants it
# names, so one that came back under a new name would go unseen. Whole string
# literals, up to the number where they have one: "Download \(" may not come back,
# and the button that agrees to the terms may be called Download.
#
# This reads StemsCopy.swift only. A word written straight into a view or a menu
# is not seen here.
stems_copy=HomeRec/HomeRec/Stems/StemsCopy.swift
stems_removed_copy=(
  '"stems"' '"On"' '"Splits each new recording into vocals, drums, bass and other, on this Mac."'
  '"Read the terms"' '"setting up…"' '"download failed"' '"no connection"' '"not enough space"'
  '"downloading \(' "\"Another recording's stems are being made first.\"" '"Cancel download"'
  '"Off. Download available' '"Download \(' 'from the next recording'
)
removed_args=()
for phrase in "${stems_removed_copy[@]}"; do removed_args+=(-e "$phrase"); done
if [ ! -f "$stems_copy" ]; then
  bad "$stems_copy is missing; the removed Stems words cannot be looked for"
elif removed_hits=$(grep -HnF "${removed_args[@]}" "$stems_copy"); then
  bad "Removed Stems words are back:"
  printf '%s\n' "$removed_hits" | sed 's/^/      /'
else
  ok "None of the first Stems design's words are back in StemsCopy.swift"
fi

# describes_stems: prints each sentence on stdin that describes splitting audio
# into its instruments, whatever it calls the feature. Both halves must be in
# one sentence, because each alone is ordinary recorder talk ("isolate a running
# app", "record vocals from a USB input"). Docs wrap lines anywhere, so lines
# are joined first, except where Markdown starts a new block.
describes_stems() {
  perl -0777 -ne '
    s/\n(?=[ \t]*(?:\n|[-*+>#|]|\d+\.[ \t]))/\x01/g;
    s/\s+/ /g;
    my $part = qr/\b(?:vocals?|drums?|bass(?:lines?)?|instruments?)\b/i;
    my $split = qr/\b(?:(?:split|separate|isolate|extract)s?|splitting|(?:separat|isolat|extract)(?:ed|ing|ion))\b/i;
    for my $sentence (split /\x01|(?<=[.!?])[*_)"]*\s/) {
      print "$sentence\n" if $sentence =~ $part && $sentence =~ $split;
    }
  '
}

# 2–4. The flag against what the docs say.
if [ -n "$stems_flag" ]; then
  readme_claims_one=0
  readme_has_marker=0
  readme_stems=$(grep -niwE 'stems?' README.md)
  flat README.md | grep -qF "$stems_old_claim" && readme_claims_one=1
  flat README.md | grep -qF "$stems_marker" && readme_has_marker=1

  if [ "$stems_flag" = false ]; then
    if [ -z "$readme_stems" ]; then
      ok "Stems is dark and README does not mention it"
    else
      bad "Stems is dark, but README mentions it; the docs describe a feature this build does not have:"
      printf '%s\n' "$readme_stems" | sed 's/^/      /'
    fi
    if ! readme_describes=$(describes_stems < README.md); then
      bad "Could not search README for a description of Stems (is perl installed?)"
    elif [ -z "$readme_describes" ]; then
      ok "README does not describe splitting a take into its instruments either"
    else
      bad "Stems is dark, but README describes it without naming it:"
      printf '%s\n' "$readme_describes" | sed 's/^/      /'
    fi
    note "Stems is dark: NOTICE and Credits need no model line yet"
  else
    [ "$readme_claims_one" -eq 0 ] \
      && ok "Stems ships and README no longer says \"$stems_old_claim\"" \
      || bad "Stems ships, but README still says \"$stems_old_claim\""
    [ "$readme_has_marker" -eq 1 ] \
      && ok "README says \"$stems_marker\"" \
      || bad "Stems ships, but README does not say \"$stems_marker\""
    if [ ! -f SECURITY.md ]; then
      bad "Stems ships, but SECURITY.md is missing"
    elif flat SECURITY.md | grep -qF "$stems_old_claim"; then
      bad "Stems ships, but SECURITY.md still says \"$stems_old_claim\""
    else
      ok "SECURITY.md no longer says \"$stems_old_claim\""
    fi
    # Withdrawing the only model is how Stems is turned back once people have it:
    # the flag stays on, or the app would not run the code that deletes the model.
    if [ -n "$catalog_pinned" ]; then
      [ "$((catalog_pinned + catalog_withdrawn))" -gt 0 ] \
        && ok "Stems ships, and the catalog offers a model or withdraws one" \
        || bad "Stems ships, but the catalog offers no model and withdraws none; pin one in ModelCatalog.shipped, or to turn Stems back list the model's id in its revokedModelIDs"
    fi
    if [ -z "$stems_model_line" ]; then
      bad "Stems ships, but stems_model_line in this script is empty; set it to NOTICE's model line in the flip commit"
    else
      for f in NOTICE "$stems_credits"; do
        if [ ! -f "$f" ]; then
          bad "Stems ships, but $f is missing"
        elif flat "$f" | grep -qF "$stems_model_line"; then
          ok "$f carries the model line"
        else
          bad "Stems ships, but $f lacks the model line: $stems_model_line"
        fi
      done
    fi
  fi

  # Notes become the update dialog's text: Unreleased ones with the next release, and
  # the newest version's with the one that is being made. Dark work in them would
  # announce a feature the release does not contain (review G3).
  # changelog_section NAME: the lines of one section, without its heading.
  changelog_section() { awk -v h="## [$1]" 'index($0, h) == 1 { on = 1; next } on && /^## / { exit } on { print }' CHANGELOG.md; }
  newest_section=$(sed -nE 's/^## \[([0-9][^]]*)\].*/\1/p' CHANGELOG.md | head -1)
  if [ "$stems_flag" = true ]; then
    ok "Stems ships, so CHANGELOG [Unreleased] may describe it"
  else
    for section in Unreleased ${newest_section:+"$newest_section"}; do
      notes=$(changelog_section "$section")
      stems_notes=$(grep -iwE 'stems?' <<< "$notes")
      if [ -z "$stems_notes" ]; then
        ok "CHANGELOG [$section] does not mention Stems while it is dark"
      else
        bad "CHANGELOG [$section] mentions Stems while it is dark:"
        printf '%s\n' "$stems_notes" | sed 's/^/      /'
      fi
      if ! notes_describe=$(describes_stems <<< "$notes"); then
        bad "Could not search CHANGELOG [$section] for a description of Stems (is perl installed?)"
      elif [ -n "$notes_describe" ]; then
        bad "CHANGELOG [$section] describes Stems while it is dark, without naming it:"
        printf '%s\n' "$notes_describe" | sed 's/^/      /'
      fi
    done
  fi

  # The other way round, what a release that offers a model has to say. Any version's
  # section will do: the ones after it have nothing to add. A release that has
  # withdrawn its only model is asked nothing, because there Stems is off again.
  if [ "$stems_flag" = true ] && [ "$catalog_pinned" = 0 ] && [ "$catalog_withdrawn" -gt 0 ]; then
    note "This release only withdraws a model, so CHANGELOG and the documents need not say that Stems is there"
  else
    if [ "$stems_flag" = true ]; then
      awk '/^## \[/ { on = !/^## \[Unreleased\]/ } on { print }' CHANGELOG.md | grep -w 'Stems' > /dev/null \
        && ok "CHANGELOG names Stems in a version's section" \
        || bad "Stems ships, but no version's section of CHANGELOG names it; what is under Unreleased is not in the update dialog"
    fi
    off_wrong=0
    for pair in "${stems_off_sentences[@]}"; do
      doc=${pair%%|*}
      sentence=${pair#*|}
      if [ ! -f "$doc" ]; then
        bad "$doc is missing; it has a sentence about Stems being off"
        off_wrong=1
      elif flat "$doc" | grep -F -- "$sentence" > /dev/null; then
        [ "$stems_flag" = false ] || { bad "Stems ships, but $doc still says \"$sentence\""; off_wrong=1; }
      elif [ "$stems_flag" = false ]; then
        bad "$doc no longer says \"$sentence\". Put it back, or put its new words in stems_off_sentences in this script, so that they aren't forgotten when Stems is switched on"
        off_wrong=1
      fi
    done
    if [ "$off_wrong" -eq 0 ]; then
      [ "$stems_flag" = true ] \
        && ok "No document says that Stems is off any more" \
        || ok "The ${#stems_off_sentences[@]} sentences that say that Stems is off are where this script looks for them"
    fi
  fi

  # 5. The live Privacy page, in --release only: CI must never depend on the
  # network, and a candidate is not yet public. Everything except a page that
  # proves the disclosure fails, so an outage cannot wave a release through.
  if [ "$mode" = release ] && [ "$stems_flag" = true ]; then
    # The URL may be overridden, but a release is only vouched for by the real
    # page over HTTPS. Anything else (a file://, a local server) is for the
    # harness, which says so explicitly; without that, an override fails.
    privacy_url=${HOME_REC_PRIVACY_URL:-https://homerec.app/privacy}
    # Bash 3.2 (macOS) treats an empty array as unset under `set -u`, hence
    # the `+` expansion below.
    curl_protocols=(--proto =https --proto-redir =https)
    [ "${HOME_REC_CHECK_DOCS_HARNESS:-}" = 1 ] && curl_protocols=()
    if [ "${HOME_REC_CHECK_DOCS_HARNESS:-}" != 1 ] && [[ "$privacy_url" != https://* ]]; then
      bad "HOME_REC_PRIVACY_URL is $privacy_url, not an https:// URL; the Stems privacy check fails closed"
    elif page=$(curl -fsSL ${curl_protocols[@]+"${curl_protocols[@]}"} --max-time 30 "$privacy_url" 2>/dev/null) && [ -n "$page" ]; then
      page=$(printf '%s' "$page" | sed -e 's/<[^>]*>/ /g' | tr -s '[:space:]' ' ')
      if ! grep -qiF "$stems_marker" <<< "$page"; then
        bad "Privacy page $privacy_url lacks \"$stems_marker\""
      elif grep -qiF "$stems_old_claim" <<< "$page"; then
        bad "Privacy page $privacy_url still says \"$stems_old_claim\""
      else
        ok "Privacy page $privacy_url discloses the model download"
      fi
    else
      bad "Could not fetch $privacy_url; the Stems privacy check fails closed"
    fi
  elif [ "$mode" = release ]; then
    note "Stems is dark: the live Privacy page is not checked"
  elif [ "$stems_flag" = true ]; then
    note "The live Privacy page is checked only with --release"
  fi
else
  note "Stems flag unreadable: README, NOTICE, Credits, CHANGELOG and Privacy checks skipped"
fi

# 6–7 read what git tracks, so untracked local models (.claude/stems/) are
# ignored. Without a repository they cannot run, and must not pass silently.
if ! tracked=$(git -c core.quotePath=false ls-files 2>/dev/null); then
  bad "Not a git checkout: the network, fixture and model checks need git ls-files"
else
  # 6. Network allowlist. The app's only request today is Sparkle's, made in
  # Sparkle's own code. The model download is the second, and the docs
  # describe exactly that one, so it may happen in one file. Comment lines are
  # skipped so a note about the API is not mistaken for a use of it.
  net_pattern='URLSession|URLRequest|NSURLConnection|NWConnection|NWListener|NWBrowser|NWPathMonitor|import[[:space:]]+Network|CFSocket|CFStreamCreatePairWithSocket|import[[:space:]]+WebKit|WKWebView'
  net_files=$(grep -rnE --include='*.swift' "$net_pattern" HomeRec/HomeRec \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' | cut -d: -f1 | sort -u)
  net_other=$(printf '%s\n' "$net_files" | grep -vxF "$stems_downloader" | grep .)
  if [ -n "$net_other" ]; then
    bad "Networking APIs outside $stems_downloader:"
    printf '%s\n' "$net_other" | sed 's/^/      /'
  elif [ -n "$net_files" ]; then
    ok "Networking APIs appear only in $stems_downloader"
  else
    ok "No networking APIs in the app target ($stems_downloader is the only file allowed them)"
  fi

  # 7. Fixtures and weights. This repository is public: no recorded or
  # third-party audio, nothing from MUSDB, and no model weights. Test models
  # are small synthetic .aar archives, and only in the fixtures folder, whose
  # size is capped because every regeneration stays in git history for good.
  tracked_audio=$(grep -iE '\.(wav|flac|m4a|mp3|aif|aiff|aifc|caf|mp4)$' <<< "$tracked")
  [ -z "$tracked_audio" ] \
    && ok "No tracked audio files" \
    || { bad "Tracked audio files (generate fixtures in test code instead):"; printf '%s\n' "$tracked_audio" | sed 's/^/      /'; }
  tracked_musdb=$(grep -i 'musdb' <<< "$tracked")
  [ -z "$tracked_musdb" ] \
    && ok "No tracked path mentions MUSDB" \
    || { bad "Tracked paths mention MUSDB:"; printf '%s\n' "$tracked_musdb" | sed 's/^/      /'; }
  tracked_models=$(grep -iE '\.(mlpackage|mlmodelc)(/|$)|\.mlmodel$' <<< "$tracked")
  [ -z "$tracked_models" ] \
    && ok "No tracked Core ML models (.mlpackage, .mlmodel, .mlmodelc)" \
    || { bad "Tracked Core ML models:"; printf '%s\n' "$tracked_models" | sed 's/^/      /'; }
  stray_aar=$(grep -iE '\.aar$' <<< "$tracked" | grep -vF "$stems_fixtures/")
  [ -z "$stray_aar" ] \
    && ok "Every tracked .aar is under $stems_fixtures/" \
    || { bad "Tracked .aar outside $stems_fixtures/:"; printf '%s\n' "$stray_aar" | sed 's/^/      /'; }
  fixture_bytes=$(git ls-files -s -- "$stems_fixtures" | awk '{ print $2 }' \
    | git cat-file --batch-check='%(objectsize)' | awk '{ s += $1 } END { print s + 0 }')
  [ "$fixture_bytes" -le 4194304 ] \
    && ok "$stems_fixtures/ is $fixture_bytes bytes (limit 4 MiB)" \
    || bad "$stems_fixtures/ is $fixture_bytes bytes, over the 4 MiB limit"
fi

# 8. No blocking waits in stems code. Separation runs on the Swift concurrency
# pool beside a live recording, and one parked pool thread can starve the work
# that keeps a take alive. Scoped to Stems/, because the M4A encoder waits on
# a DispatchGroup by design, on its own queue, off the pool. An awaited
# `.wait()` suspends rather than blocks, and `.wait(` after a space is an enum
# case, so neither counts.
blocking=$(grep -rnE --include='*.swift' 'DispatchSemaphore|usleep\(|Thread\.sleep|[A-Za-z0-9_)?!]\.wait\(' HomeRec/HomeRec/Stems \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*//' \
  | grep -vE 'await[[:space:]]+[A-Za-z_][A-Za-z0-9_.?!]*\.wait\(')
if [ -z "$blocking" ]; then
  ok "No semaphores, sleeps or blocking waits in HomeRec/HomeRec/Stems/"
else
  bad "Blocking waits in stems code (suspend with async/await instead):"
  printf '%s\n' "$blocking" | sed 's/^/      /'
fi

# 8b. No hidden disk access in stems code. `URL(fileURLWithPath:)` and
# `appendingPathComponent(_:)` ask the disk whether the path is a folder unless
# `isDirectory:` tells them, and the standardizing calls ask it about links. On
# the main actor any of them can freeze Record, Stop and ⌘Q on a share that has
# stopped answering, and nothing at the call site says so. `StemPath` is the
# replacement and explains the measurements.
#
# ModelStore may standardize: it runs on the installer's queue, over the app's
# own folder, and resolves links on purpose before it deletes anything.
# `NSString`'s appendingPathComponent only joins text, so `as NSString)` is let
# through. Whole files are read, so an argument list may span lines; a nested
# call's `isDirectory:` does not count for the outer one.
# Through xargs, because GNU find refuses a second `{}`, and the script has some.
hidden_io=$(find HomeRec/HomeRec/Stems -name '*.swift' -print0 | xargs -0 perl -0777 -ne '
  my ($file, $text) = ($ARGV, $_);
  $text =~ s{^([ \t]*)//[^\n]*}{$1}mg;
  $text =~ s{[ \t]//[^\n"]*$}{}mg;
  my $report = sub {
    my $line = 1 + (substr($text, 0, $_[0]) =~ tr/\n//);
    (my $call = $_[1]) =~ s/\s+/ /g;
    print "$file:$line: $call\n";
  };
  while ($text =~ m{(?:\bURL(?:\.init)?(?=\(\s*fileURLWithPath:)|(?<!as NSString\))\.appendingPathComponent)(\((?:[^()]|(?1))*\))}g) {
    my ($at, $call, $arguments) = ($-[0], $&, substr($1, 1, -1));
    1 while $arguments =~ s/\([^()]*\)//g;
    $report->($at, $call) unless $arguments =~ /\bisDirectory:/;
  }
  next if $file =~ m{/ModelStore\.swift$};
  while ($text =~ m{\.(?:standardizedFileURL|standardized|standardize\(\)|standardizingPath|resolvingSymlinksInPath|resolveSymlinksInPath)\b}g) {
    $report->($-[0], $&);
  }
')
hidden_io_status=$?
if [ "$hidden_io_status" -ne 0 ]; then
  bad "Could not search HomeRec/HomeRec/Stems/ for hidden disk access (is perl installed?)"
elif [ -z "$hidden_io" ]; then
  ok "No URL is built or tidied by asking the disk in HomeRec/HomeRec/Stems/"
else
  bad "Hidden disk access in stems code (pass isDirectory:, or use StemPath):"
  printf '%s\n' "$hidden_io" | sed 's/^/      /'
fi

# 9. Quit and updates never wait on stems. The runner observes quit and the
# update gate; nothing on those paths may ask it anything, or a stuck
# separation could hold up ⌘Q or an update. The runner's tests prove the
# behaviour, but a test host cannot read the source tree, so the "names
# nothing from stems" half lives here.
#
# The predicates themselves are in AppSafetyGates.swift, so that file is read
# with the two types that consume them, and the two call sites that hand them
# over are pinned to exactly one line each: a predicate rebuilt inline at a
# call site would otherwise escape every file this reads. A missing file
# fails, so a rename cannot turn the guard into a silent pass. "system"
# contains the letters of "stem", so the word is removed before matching
# rather than the line dropped: `stemQueue.isRunning && systemIdle` is caught.
gate_files=(
  HomeRec/HomeRec/AppSafetyGates.swift
  HomeRec/HomeRec/TerminationCoordinator.swift
  HomeRec/HomeRec/UpdaterController.swift
)
missing_gates=()
for f in "${gate_files[@]}"; do [ -f "$f" ] || missing_gates+=("$f"); done
if [ "${#missing_gates[@]}" -gt 0 ]; then
  bad "Quit and update gate files are missing, so they cannot be checked for stems: ${missing_gates[*]}"
else
  stems_on_quit=$(awk '
    /^[[:space:]]*\/\// { next }
    { l = tolower($0); gsub(/system/, "", l); if (l ~ /stem/) print FILENAME ":" FNR ":" $0 }
  ' "${gate_files[@]}")
  if [ -z "$stems_on_quit" ]; then
    ok "Quit and the update gate name nothing from stems"
  else
    bad "Quit or the update gate refers to stems (they must never wait on separation):"
    printf '%s\n' "$stems_on_quit" | sed 's/^/      /'
  fi
fi

# Both gates, and the update gate's release stream, bottom out in three
# members: RecorderViewModel.allowsProcessTermination, its publisher, and
# RecordingState.allowsUpdateInstall. Production wiring edits
# RecorderViewModel, so their bodies are read too: a stems term in any of
# them would make ⌘Q or an update wait on separation.
gate_bodies=$(awk '
  FNR == 1 { inside = 0 }
  /var (allowsProcessTermination|allowsProcessTerminationPublisher|allowsUpdateInstall)[: ]/ { inside = 1 }
  inside && !/^[[:space:]]*\/\// {
    l = tolower($0); gsub(/system/, "", l)
    if (l ~ /stem/) print FILENAME ":" FNR ":" $0
  }
  inside && /^    }[[:space:]]*$/ { inside = 0 }
' HomeRec/HomeRec/RecorderViewModel.swift HomeRec/HomeRec/RecordingState.swift)
body_count=$(grep -cE 'var (allowsProcessTermination|allowsProcessTerminationPublisher): ' HomeRec/HomeRec/RecorderViewModel.swift)
state_count=$(grep -cE 'var allowsUpdateInstall: Bool' HomeRec/HomeRec/RecordingState.swift)
if [ "$body_count" -ne 2 ] || [ "$state_count" -ne 1 ]; then
  bad "Could not find the gate members (RecorderViewModel.allowsProcessTermination and its publisher, RecordingState.allowsUpdateInstall); update guard 9"
elif [ -z "$gate_bodies" ]; then
  ok "The recorder's termination and update-install members name nothing from stems"
else
  bad "The recorder's termination or update-install members refer to stems:"
  printf '%s\n' "$gate_bodies" | sed 's/^/      /'
fi

# pin_gate FILE LABEL FUNCTION: FILE hands LABEL over on exactly one code line,
# and that line is the closure calling AppSafetyGates.FUNCTION and nothing else.
pin_gate() {
  local file=$1 label=$2 function=$3 uses want
  uses=$(grep -nF "$label:" "$file" 2>/dev/null | grep -vE '^[0-9]+:[[:space:]]*//')
  want="^[0-9]+:[[:space:]]*$label: \\{ \\[weak viewModel\\] in AppSafetyGates\\.$function\\(viewModel\\) \\},?[[:space:]]*\$"
  if [ "$(printf '%s' "$uses" | grep -c .)" -eq 1 ] && grep -qE "$want" <<< "$uses"; then
    ok "$file passes AppSafetyGates.$function as $label, unchanged"
  else
    bad "$file must pass \`$label: { [weak viewModel] in AppSafetyGates.$function(viewModel) }\` on one line, and nothing else as $label:"
    printf '%s\n' "${uses:-(no $label: line)}" | sed 's/^/      /'
  fi
}
pin_gate HomeRec/HomeRec/HomeRecApp.swift isSafeToQuit isSafeToQuit
pin_gate HomeRec/HomeRec/MenuBarController.swift isSafeToInstall isSafeToInstall

# 9b. The recorder never knows about stems. It says that a take is finished to
# whoever asked to be told, and lets `isQuitting` be read; stems do the rest from
# their own folder. So outside that folder only the surfaces and the wiring may
# name them, and any other file, a new one included, is taken for recording code.
# "isTemplate" has the letters of "stem" too.
may_name_stems='AppDelegate|Diagnostics|DiskSpace|HomeRecApp|Log|MenuBarController|MenuBarPopoverView|OverflowContext|OverflowMenu|RecorderView|RecordingControls|DesignSystem/Adapters/SettingsPopover'
stems_in_recorder=$(find HomeRec/HomeRec -name '*.swift' ! -path '*/Stems/*' ! -path '*/DesignSystem/Vendor/*' \
  | grep -vE "^HomeRec/HomeRec/($may_name_stems)\\.swift\$" | sort | tr '\n' '\0' | xargs -0 awk "$awk_code"'
  FNR == 1 { reveals = 0 }
  # The one thing the recorder does with them: Show in Finder selects the folder
  # it is handed, long after the take.
  /^    func revealInFinder\(/ { reveals = 1 }
  !reveals && !/^[[:space:]]*\/\// {
    l = tolower(code($0)); gsub(/system|istemplate/, "", l)
    if (l ~ /stem/) print FILENAME ":" FNR ":" $0
  }
  /^    }[[:space:]]*$/ { reveals = 0 }
')
if [ -z "$stems_in_recorder" ]; then
  ok "Recording code names nothing from stems"
else
  bad "Files that are not known surfaces of stems name them (recording code must not; add a new surface to may_name_stems):"
  printf '%s\n' "$stems_in_recorder" | sed 's/^/      /'
fi

# 9c. The files that may name stems also hold the last steps of quitting and
# updating. Each of these is read from its first line to the brace that closes it.
#
# stem_free FILE START WHAT: the code in FILE that begins at the line containing
# START names nothing from stems. A START that is gone fails.
stem_free() {
  local file=$1 start=$2 what=$3 hits
  if ! hits=$(awk -v start="$start" "$awk_code"'
    /^[[:space:]]*\/\// { next }
    !inside && index($0, start) { match($0, /^ */); indent = RLENGTH; first = FNR; inside = 1; found = 1 }
    inside {
      l = tolower(code($0)); gsub(/system|istemplate/, "", l)
      if (l ~ /stem/) print FILENAME ":" FNR ":" $0
      match($0, /^ */)
      if (FNR > first && RLENGTH <= indent && $0 ~ /^ *}/) inside = 0
    }
    END { exit !found }
  ' "$file" 2>/dev/null); then
    bad "Could not find \`$start\` in $file, so $what cannot be checked for stems; update guard 9"
  elif [ -z "$hits" ]; then
    ok "$what names nothing from stems"
  else
    bad "$what refers to stems (it must never wait on separation):"
    printf '%s\n' "$hits" | sed 's/^/      /'
  fi
}
stem_free HomeRec/HomeRec/HomeRecApp.swift "drain: {" "What Quit waits for"
stem_free HomeRec/HomeRec/AppDelegate.swift "func applicationShouldTerminate(" "The app's answer to Quit"
stem_free HomeRec/HomeRec/MenuBarController.swift "updateGateCancellable = " "The release of a waiting update"
stem_free HomeRec/HomeRec/OverflowMenu.swift "static func appActionEntries(" "The menu's Quit and Check for Updates rows"
stem_free HomeRec/HomeRec/OverflowMenu.swift "static func updateRowTooltip(" "The tooltip of Check for Updates"

# The menu is built from one context, and since BL-200 stems are in it as well.
menu_gate=$(grep -nE 'allowsUpdateInstall:' HomeRec/HomeRec/MenuBarController.swift | grep -vE '^[0-9]+:[[:space:]]*//')
if [ "$(printf '%s' "$menu_gate" | grep -c .)" -eq 1 ] \
  && grep -qE '^[0-9]+:[[:space:]]*allowsUpdateInstall: viewModel\.allowsProcessTermination,$' <<< "$menu_gate"; then
  ok "The menu's Check for Updates follows the recorder alone"
else
  bad "HomeRec/HomeRec/MenuBarController.swift must pass \`allowsUpdateInstall: viewModel.allowsProcessTermination,\` on one line, and nothing else as allowsUpdateInstall:"
  printf '%s\n' "${menu_gate:-(no allowsUpdateInstall: line)}" | sed 's/^/      /'
fi

# 10. The Release-binary check (scripts/check-release-binary.sh) proves the
# Debug-only developer arguments are compiled out by searching the built app for
# their defaults keys. Renaming a key in Swift alone, or adding one, would leave
# it searching for a string no build contains, and passing forever.
release_check=scripts/check-release-binary.sh
dev_key_decls=$(grep -E 'static[[:space:]]+(let|var)[[:space:]]+dev[A-Za-z0-9_]*DefaultsKey([^A-Za-z0-9_]|$)' "$stems_feature" 2>/dev/null \
  | grep -vE '^[[:space:]]*//')
dev_key_re='^[[:space:]]*static let dev[A-Za-z0-9_]*DefaultsKey[[:space:]]*=[[:space:]]*"([^"\\]+)"[[:space:]]*$'
if ! grep -qE 'static let devEnabledDefaultsKey[^A-Za-z0-9_]' <<< "$dev_key_decls"; then
  bad "Could not read one \`static let devEnabledDefaultsKey = \"…\"\` line from $stems_feature, so $release_check cannot be checked against it"
fi
while IFS= read -r decl; do
  [ -n "$decl" ] || continue
  if ! [[ "$decl" =~ $dev_key_re ]]; then
    bad "A developer key in $stems_feature is not one \`static let dev…DefaultsKey = \"…\"\` line, so $release_check cannot be checked against it: ${decl#"${decl%%[![:space:]]*}"}"
    continue
  fi
  dev_key=${BASH_REMATCH[1]}
  if grep -qxE "[[:space:]]*$dev_key[[:space:]]*" "$release_check" 2>/dev/null; then
    ok "$release_check searches for the developer key \"$dev_key\""
  else
    bad "$release_check does not list the developer key \"$dev_key\" from $stems_feature"
  fi
done <<< "$dev_key_decls"

# CI runs that check on its own Release build. Preview is a Release build too,
# made on a developer's Mac and used like the shipped app, so its script must
# run it on what it built, before it replaces the installed copy.
preview_script=scripts/build-preview.sh
if awk '
  /^[[:space:]]*#/ { next }
  /^scripts\/check-release-binary\.sh "\$app"$/ { checked = 1 }
  /^mkdir -p "\$HOME\/Applications"/ { installs = 1; ok = checked; exit }
  END { exit !(installs && ok) }
' "$preview_script" 2>/dev/null; then
  ok "$preview_script runs $release_check before it installs"
else
  bad "$preview_script must run \`$release_check \"\$app\"\` on a line of its own before it installs into ~/Applications"
fi

# The release itself is built on a Mac too, not by CI. Its script must search the
# very app it ships, so after the last time it says which one that is, and before
# Apple is sent it, and must stop at what the search finds, which only set -e does.
dmg_script=scripts/build-dmg.sh
if awk '
  /^[[:space:]]*#/ { next }
  /^[[:space:]]*set / { stops = ($0 == "set -euo pipefail") }
  /^APP=/ { checked = 0 }
  /^scripts\/check-release-binary\.sh "\$APP"$/ { checked = stops }
  /notarytool submit/ { submits = 1; ok = checked; exit }
  END { exit !(submits && ok) }
' "$dmg_script" 2>/dev/null; then
  ok "$dmg_script runs $release_check before it sends the app to Apple"
else
  bad "$dmg_script must run \`$release_check \"\$APP\"\` on a line of its own under \`set -euo pipefail\`, after the last APP= line and before the app is sent to Apple"
fi
echo

# --- release evidence (BL-179) -----------------------------------------------
# v1.1.1 shipped on 2026-08-22 with no manual-acceptance entry: the run log
# stopped at v1.1.0. That is the release which fixed microphone recording, and
# this project's own standing lesson is that the automated suite has passed
# while a shipped feature was broken three separate times — the manual pass is
# the only gate that has ever caught those. An unenforced checklist is a
# checklist that gets skipped exactly when the release is urgent.
echo "Release evidence:"

# Read only the newest version entry. A matching field in an older entry
# cannot fill a gap in the current one.
runlog=$(awk '
  /^## v[0-9]/ {
    if (entry) exit
    entry = 1
  }
  entry { print }
' docs/manual-acceptance.md)
runlog_version=$(printf '%s\n' "$runlog" | awk 'NR == 1 { print substr($2, 2) }')
source_commit=
accepted_digest=

runlog_field() {
  awk -v label="- $1:" '
    index($0, label) == 1 {
      count++
      value = substr($0, length(label) + 1)
    }
    END {
      if (count == 1 && value ~ /^ `[0-9a-f]+`$/) {
        print substr(value, 3, length(value) - 3)
      }
    }
  ' <<< "$runlog"
}

if [ -n "$VERSION" ]; then
  if [ "$runlog_version" != "$VERSION" ]; then
    bad "MARKETING_VERSION is $VERSION but the newest run-log entry is v${runlog_version:-<missing>}"
  elif [ "$VERSION" = 1.1.3 ] && [ "$mode" = docs ]; then
    ok "Manual-acceptance run log covers historical v$VERSION"
  else
    source_commit=$(runlog_field "Tested source commit")
    accepted_digest=$(runlog_field "Tested DMG SHA-256")
    if [[ "$source_commit" =~ ^[0-9a-f]{40}$ && "$source_commit" =~ [1-9a-f] ]]; then
      ok "Manual-acceptance run log records a full source commit for v$VERSION"
    else
      bad "The v$VERSION run log needs one full Tested source commit"
    fi
    if [[ "$accepted_digest" =~ ^[0-9a-f]{64}$ && "$accepted_digest" =~ [1-9a-f] ]]; then
      ok "Manual-acceptance run log records a DMG SHA-256 for v$VERSION"
    else
      bad "The v$VERSION run log needs one full Tested DMG SHA-256"
    fi
  fi

  # CI splits with a stand-in model on a virtual Mac, so with Stems shipping the
  # entry must say on which real Macs it was tried. The capitals are the template's.
  runlog_stems=$(grep '^[-] Stems:' <<< "$runlog")
  # Match the hardware template, including names like "iMac" and "MacBook Air".
  machine='[^()]*\([^()]*Mac[^()]*, macOS [0-9]+(\.[0-9]+)*\)'
  full_run="^- Stems: full, $machine and $machine[[:space:]]*$"
  short_run="^- Stems: short, $machine[[:space:]]*$"
  if [ "$stems_flag" = false ]; then
    note "Stems is dark: the run log needs no Stems line yet"
  elif [ "$stems_flag" != true ]; then
    note "Stems flag unreadable: the run log's Stems line is not checked"
  elif [ "$catalog_pinned" = 0 ] && [ "$catalog_withdrawn" -gt 0 ]; then
    note "This release only withdraws a model, so the run log needs no Stems line: nothing is split any more"
  elif ! grep -qE '^- Stems: (full|short),.*[^[:space:]]' <<< "$runlog_stems"; then
    bad "Stems ships, but the newest run-log entry has no line that begins \"- Stems: full,\" or \"- Stems: short,\" and names the Macs; see \"Stems on real hardware\" in docs/manual-acceptance.md"
  elif grep -qwE 'MODEL|VERSION' <<< "$runlog_stems"; then
    bad "The Stems line of the newest run-log entry still has the template's words MODEL or VERSION; name the Macs and their macOS"
  elif [[ "$runlog_stems" = *$'\n'* ]] || ! [[ "$runlog_stems" =~ $full_run || "$runlog_stems" =~ $short_run ]]; then
    bad "Use one Stems line with each Mac and its macOS version, two Macs for full or one for short. See docs/manual-acceptance.md"
  else
    ok "The newest run-log entry says on which Macs Stems was tried"
  fi

  if grep -Fq "badge/Version-$VERSION-" README.md; then
    ok "README version badge matches v$VERSION"
  else
    bad "README version badge does not say $VERSION"
  fi
  grep -Fq "**Version:** $VERSION " README.md \
    && ok "README footer matches v$VERSION" \
    || bad "README footer does not say $VERSION"
fi

if [ "$mode" != docs ] && [ "$fail" -eq 0 ]; then
  if [ "$requested_version" != "$VERSION" ]; then
    bad "Requested release v$requested_version differs from project version v$VERSION"
  fi
  if ! status=$(git status --porcelain) || [ -n "$status" ]; then
    bad "Release verification requires a clean checkout"
  fi
  if [ "$(git cat-file -t "$source_commit" 2>/dev/null)" != commit ]; then
    bad "Tested source commit $source_commit is unavailable in this checkout"
  elif git diff --quiet "$source_commit" HEAD -- . ':(exclude)docs/manual-acceptance.md'; then
    ok "HEAD matches the tested tree outside docs/manual-acceptance.md"
  else
    bad "HEAD differs from the tested tree outside docs/manual-acceptance.md"
    git diff --name-status "$source_commit" HEAD -- . ':(exclude)docs/manual-acceptance.md'
  fi
  if digest=$(shasum -a 256 < "$dmg") && [ "${digest%% *}" = "$accepted_digest" ]; then
    ok "DMG SHA-256 matches the manual-acceptance run log"
  else
    bad "DMG SHA-256 does not match the manual-acceptance run log"
  fi

  if [ "$mode" = release ]; then
    tag="refs/tags/v$VERSION"
    head=$(git rev-parse HEAD)
    if [ "$(git rev-parse --verify "${tag}^{commit}" 2>/dev/null)" != "$head" ]; then
      bad "Local tag v$VERSION must point to HEAD"
    elif remote_refs=$(git ls-remote --exit-code origin "$tag" "${tag}^{}"); then
      # Annotated tags include a peeled ref. Lightweight tags directly name a commit.
      remote_commit=$(printf '%s\n' "$remote_refs" | awk -v tag="$tag" '
        $2 == tag { direct = $1 }
        $2 == tag "^{}" { peeled = $1 }
        END { print (peeled ? peeled : direct) }
      ')
      if [ "$remote_commit" = "$head" ]; then
        ok "Published tag v$VERSION points to the verified commit"
      else
        bad "Published tag v$VERSION points to $remote_commit instead of $head"
      fi
    else
      bad "Could not verify published tag v$VERSION on origin"
    fi
  fi
fi

echo
if [ "$fail" -eq 0 ]; then
  echo "All documented facts still hold."
else
  echo "Docs and reality disagree. Fix the code or fix the docs — do not ignore this."
fi
exit "$fail"

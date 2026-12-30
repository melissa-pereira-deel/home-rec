# Cutting a release (BL-036)

> **Goal:** publish a notarized `HomeRec.dmg` to GitHub Releases so the
> `releases/latest/download/HomeRec.dmg` URL serves the newest version
> automatically and the website's download button never breaks across versions.

This guide covers the per-release flow. One-time setup lives in
[`build.md`](build.md) and [`notarization.md`](notarization.md).

## Prerequisites (one-time)

- Developer ID Application identity in the login Keychain. Verify with:
  ```bash
  security find-identity -v -p codesigning | grep "Developer ID Application"
  ```
- A stored notarytool profile in the Keychain. `scripts/build-dmg.sh` checks it
  first and stops before building if it cannot sign in. If that happens, see
  [When the notary service refuses the profile](notarization.md#when-the-notary-service-refuses-the-profile).
  To check before tagging rather than after, run the same call by hand:
  ```bash
  xcrun notarytool history --keychain-profile "HomeRecNotary"
  ```
- `create-dmg` installed: `brew install create-dmg`
- `gh` CLI authenticated against the repo: `gh auth status`
- Python 3 for staging and appcast enclosure verification

## Per-release flow

Run all of this from the repo root.

Build the candidate after bumping the version, run manual acceptance on the
preserved DMG, and commit the acceptance evidence before merging and tagging.
The release check compares the tagged tree with the tested source and the
published DMG with the digest recorded during acceptance.

### 1. Cut a release branch and bump the version

```bash
git checkout main
git pull --ff-only
git status --short    # should be empty
VERSION=1.2.0         # SemVer: a minor bump when the release adds something
git checkout -b "release/$VERSION"
```

In this one commit:

- **`MARKETING_VERSION`** in all six build configurations.
- **`CURRENT_PROJECT_VERSION`** in all six build configurations. Sparkle
  compares this number with the previous release's build number. Use a higher
  value following the existing convention (`1.2.0` → `10200`).
  `check-docs.sh` verifies that all six configurations agree on both values.
- **`CHANGELOG.md`:** rename `## [Unreleased]` to `## [$VERSION] - YYYY-MM-DD`
  and open a fresh empty `## [Unreleased]` above it. The build reads the
  release notes out of that heading by name, so skipping this ships an
  **empty** GitHub release and an empty Sparkle update sheet — with no error,
  because there is nothing malformed about a changelog whose newest section is
  still called Unreleased.
- **`README.md`:** the version badge and the footer.

Push the branch and open its PR. **CI's Docs check fails on this commit, on
purpose:** there is no run-log entry for `$VERSION` yet. That is the gate
working, not a fault to fix by writing an entry.

### 2. Build from a clean checkout and preserve the candidate

Use a fresh detached worktree at the version-bump commit. The candidate
directory lives outside the build worktree so a rebuild cannot overwrite it.
Keep the directory path and the full source commit for the acceptance pass.

```bash
SOURCE_COMMIT=$(git rev-parse HEAD)
RC_DIR=$(mktemp -d "${TMPDIR:-/tmp}/HomeRec-v$VERSION.XXXXXX")
BUILD_DIR="$RC_DIR/build"

(
  set -e
  git worktree add --detach "$BUILD_DIR" "$SOURCE_COMMIT"
  cd "$BUILD_DIR"
  dirty=$(git status --porcelain --ignored)
  test -z "$dirty" || exit 1
  TEAM_ID=S3J47F2UXA AC_PROFILE=HomeRecNotary ./scripts/build-dmg.sh
  cp dist/HomeRec.dmg dist/HomeRec.dmg.sha256 "dist/appcast-item-$VERSION.xml" "$RC_DIR/"
)

printf 'Tested source commit to record after acceptance: %s\n' "$SOURCE_COMMIT"
printf 'Candidate artifacts: %s\n' "$RC_DIR"
```

The build archives and signs the app, notarizes and staples the app and its
DMG, verifies the DMG, and produces the Sparkle entry. Continue once it succeeds.
Keep the three copied files together through publication. Copy them to durable
storage if the release will outlast the temporary directory.

For a noninteractive build, set `DMG_SKIP_FINDER_LAYOUT=1` before running the
command above. This uses Finder's standard layout with the app and Applications
link. Use that same DMG throughout testing and publication.

### 3. Read the notes the update dialog will show

An empty or developer-facing section is the last screen a user sees before
accepting the update:

```bash
awk -v v="$VERSION" '$0 ~ "^## \\["v"\\]" {f=1; next} /^## \[/ {f=0} f' \
  "$BUILD_DIR/CHANGELOG.md" | sed '/^---$/d'
```

That must print the section body, written for someone who records music, not
for someone who builds the app. The same text is in the appcast entry's
`<description>`.

### 4. Run the manual pass on that DMG, then record it

Work through [the manual acceptance checklist](../manual-acceptance.md) on
`$RC_DIR/HomeRec.dmg`, using this DMG as **N+1** for the staging feed. The
staging script serves a copy of the saved item with the enclosure rewritten
to localhost. Point the staging N build at the staging feed.

```bash
scripts/staging-feed.sh "$RC_DIR/appcast-item-$VERSION.xml" "$RC_DIR/HomeRec.dmg"
```

After the pass, get the digest of the file you tested and verify its sidecar.

```bash
(
  set -eo pipefail
  cd "$RC_DIR"
  shasum -a 256 HomeRec.dmg | cmp - HomeRec.dmg.sha256
  shasum -a 256 HomeRec.dmg
)
```

Add the newest entry to the run log with the version, date and results. Record
the full `$SOURCE_COMMIT` and digest in the two fields documented in the run
log. Commit only `docs/manual-acceptance.md` and run this gate before merging.

```bash
scripts/check-docs.sh --candidate "$VERSION" "$RC_DIR/HomeRec.dmg"
```

### 5. Merge, verify the merged tree, then tag

If Stems ships, first see that the Privacy page online says so, because `--release`
looks only after the tag is public. This prints `1`, then `0`:

```bash
PAGE=$(curl -fsSL https://homerec.app/privacy | sed 's/<[^>]*>/ /g' | tr -s '[:space:]' ' ')
grep -ciF "only if you turn on Stems" <<< "$PAGE"
grep -ciF "one kind of network request" <<< "$PAGE"
```

On `main`, run the same candidate check before tagging. It compares all tracked
paths, including packaging assets and release notes, with the source recorded
in the run log. Only the acceptance log is excluded. If the check reports a
tree difference, build and test a new candidate from the updated source.

```bash
(
  set -e
  git checkout main
  git pull --ff-only
  scripts/check-docs.sh --candidate "$VERSION" "$RC_DIR/HomeRec.dmg"
  git tag -a "v$VERSION" -m "Home Rec v$VERSION"
  git push origin "refs/tags/v$VERSION"
  scripts/check-docs.sh --release "$VERSION" "$RC_DIR/HomeRec.dmg"
)
```

### 6. Publish the GitHub Release with the tested DMG

Run this from the clean checkout at the release commit. The gate requires the
local and published tags to resolve to the checked commit. GitHub's
`--verify-tag` also requires a published tag.

If this release offers a model for Stems, first check that its file is still at its
address, with `scripts/stems/verify-model.sh` and that address
([Offering a model for download](#offering-a-model-for-download)).

```bash
scripts/check-docs.sh --release "$VERSION" "$RC_DIR/HomeRec.dmg" &&
  ( set -o pipefail; cd "$RC_DIR" && shasum -a 256 HomeRec.dmg | cmp - HomeRec.dmg.sha256 ) &&
  gh release create "v$VERSION" --verify-tag \
    --title "Home Rec v$VERSION" \
    --notes-file <(awk -v v="$VERSION" 'index($0, "## [" v "]") == 1 {f=1; next} /^## \[/ {f=0} f' CHANGELOG.md | sed '/^---$/d') \
    "$RC_DIR/HomeRec.dmg" \
    "$RC_DIR/HomeRec.dmg.sha256"
```

### 7. Verify the appcast enclosure before deploying it

Download the public DMG from the version-pinned enclosure URL in the saved
appcast item. Check those bytes against the digest in the committed acceptance
log. The sidecar must contain the canonical checksum line for `HomeRec.dmg`.

```bash
(
  set -eo pipefail
  BASE_URL="https://github.com/melissa-pereira-deel/home-rec/releases/download/v$VERSION"
  ENCLOSURE_URL=$(python3 - "$RC_DIR/appcast-item-$VERSION.xml" "$BASE_URL/HomeRec.dmg" <<'PYTHON'
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

item_path, expected_url = sys.argv[1:]
fragment = Path(item_path).read_text(encoding="utf-8")
root = ET.fromstring(
    '<feed xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
    + fragment + "</feed>"
)
enclosures = root.findall("./item/enclosure")
if len(root) != 1 or len(enclosures) != 1:
    sys.exit("Expected one appcast item with exactly one enclosure.")

url = enclosures[0].get("url")
if url != expected_url:
    sys.exit(f"Expected version-pinned enclosure {expected_url}. Found {url!r}.")
print(url)
PYTHON
  )
  PUBLIC_DIR=$(mktemp -d "${TMPDIR:-/tmp}/HomeRec-public.XXXXXX")
  trap 'rm -r "$PUBLIC_DIR"' EXIT
  curl -fLsS "$ENCLOSURE_URL" -o "$PUBLIC_DIR/HomeRec.dmg"
  scripts/check-docs.sh --release "$VERSION" "$PUBLIC_DIR/HomeRec.dmg"
  curl -fLsS "$BASE_URL/HomeRec.dmg.sha256" -o "$PUBLIC_DIR/HomeRec.dmg.sha256"
  ( cd "$PUBLIC_DIR" && shasum -a 256 HomeRec.dmg | cmp - HomeRec.dmg.sha256 )
)
```

### 8. Verify the website download

```bash
curl -fLsSI https://github.com/melissa-pereira-deel/home-rec/releases/latest/download/HomeRec.dmg \
  | grep -Ei "^(HTTP|content-length|content-type)"
```

Expect a redirect to the new release's `HomeRec.dmg` and a successful CDN
response with the candidate's file size.

### 9. Publish the appcast entry — after the release, never before

After the published DMG passes step 7, paste the original
`$RC_DIR/appcast-item-$VERSION.xml` into `<channel>` in `public/appcast.xml`
in `home-rec-site`, **newest first**. Open a PR and wait for the site's feed
validation (BL-176). Merge to deploy the feed, then run the live-feed checks in
the checklist's **Auto-update** section.

### 10. Record it

In the private backlog: set **Current shipped release**, and move every item
that shipped from *merged, unreleased* to *shipped in v$VERSION*.

## URL pattern for the website

The website links to:

```
https://github.com/melissa-pereira-deel/home-rec/releases/latest/download/HomeRec.dmg
```

This **auto-resolves to the newest release's `HomeRec.dmg` asset** — no website
update needed for future releases. The asset name `HomeRec.dmg` is intentionally
versionless for this reason; the version lives inside the bundle.

The release notes page is at:

```
https://github.com/melissa-pereira-deel/home-rec/releases/latest
```

## Offering a model for download

`ModelCatalog.shipped` pins the model file that the app downloads. Once a release
has offered it, people have that file and have agreed to its terms, and no update
asks them again. `ShippedModelsTests` fails when a shipped entry is changed, or is
removed without being withdrawn, or when Stems is switched off after a release
offered it, and says what to do.

**Never revert the commit that switched Stems on once it was released.** It takes
the list that the test reads (`ShippedModels.all`) back as well, so the test passes,
and the update leaves the model on people's Macs for good. Withdraw the model
instead. `check-docs.sh --candidate` and `--release` compare that list with the one
in the last release's tag and stop such an update. If a version was tagged but never
published, delete its tag, or it counts as a release.

No test can see the file itself, so two rules are up to you: never replace it at its
address, and never take it down before an update has withdrawn the model. They are in
full, with the one exception, under
[Two rules that no test can guard](#two-rules-that-no-test-can-guard).

To check that a file is the one in the catalog, before you upload it and at its
address after, and once more before each release that offers it:

```bash
scripts/stems/verify-model.sh path/to/the/model.aar
scripts/stems/verify-model.sh https://address/of/the/model.aar
```

It compares the size and the hash, and says in words what is wrong.

### Switching Stems on

For the one release that offers a model for the first time. These steps go around
the per-release flow above. *The owner* decides and publishes, *the builder* changes
the code.

1. **Builder, any time before: pin the model**, in a commit of its own. Write the entry
   into `ModelCatalog.shipped`, and its id into `recommendedModelID`:

   | Field | Value |
   |---|---|
   | `id`, `version` | New ones, never used before |
   | `contract` | The one in `StemModelContract.supportedIDs` that the model was converted for |
   | `url` | Where the file will be, for good |
   | `archiveBytes`, `archiveSHA256` | From `stat -f %z` and `shasum -a 256` on the file |
   | `installedBytes` | The unpacked `model.mlpackage` and the compiled `model.mlmodelc` together |
   | `displayName`, `publisher`, `trainingData`, `licence.statement` | Words that people see. The owner agrees to them |
   | `licence.url` | The page with the full terms |
   | `licence.termsHash` | Any name for this version of the terms, such as `terms-1`. A new one asks everybody again |

   While `isShipping` is `false`, a released app does nothing with the entry. Home Rec
   Debug with Stems on offers it, and the download fails until the file is there.
   `verify-model.sh` reads the entry, so pin first, then check the file and upload it.
2. **Owner: put the new Privacy and Terms pages online**, before the tag, and before
   anybody else gets a test build with Stems. `--release` reads the Privacy page, but
   step 5 runs it after the tag has been pushed. No check reads the Terms page.
3. **Builder: step 1 as it is written**, without a word about Stems.
4. **Builder: one commit more, the last one on the release branch**, switches Stems on:

   | File | Change | Without it |
   |---|---|---|
   | `StemsFeature.swift` | `isShipping = true` | The first test of `StemsFeatureTests` fails, once it is turned round |
   | `StemsFeatureTests.swift` | Its first test expects `true`, and says why it stays so | That test fails |
   | `ShippedModels.swift` | The line that `ShippedModelsTests` prints, with the command below | That test fails |
   | `README.md` | The sentence with "only if you turn on Stems", and how to use Stems | `check-docs.sh` fails for the sentence only |
   | `README.md`, "Running tests" | No advice to leave out `-only-testing:HomeRecTests` | `check-docs.sh` fails |
   | `SECURITY.md` | Two kinds of network request | `check-docs.sh` fails |
   | `NOTICE` | The model, its publisher and its whole license | `check-docs.sh` fails for the first line only |
   | `HomeRec/HomeRec/Credits.rtf` | New, for About Home Rec. Xcode picks it up by itself | `check-docs.sh` fails |
   | `scripts/check-docs.sh` | `stems_model_line` is the first line of the model's part in `NOTICE` | `check-docs.sh` fails |
   | `CHANGELOG.md` | What is new, in this version's section, not under Unreleased | `check-docs.sh` fails if no version's section names Stems |
   | `docs/stems-dev.md`, `docs/manual-acceptance.md`, `docs/design-system.md` and this guide | Every sentence that says that Stems is switched off or that no model is offered | `check-docs.sh` fails for those in its list `stems_off_sentences`. It doesn't know others |

   Once `isShipping` is `true`, this fails and prints the line for `ShippedModels.swift`,
   from `ShippedModel(` to `),`:

   ```bash
   xcodebuild test -project HomeRec/HomeRec.xcodeproj -scheme HomeRec -destination 'platform=macOS' -only-testing:HomeRecTests/ShippedModelsTests
   ```

5. **Builder: take `SOURCE_COMMIT` in step 2 after this commit.** The Docs check in CI now fails
   for two reasons, both on purpose: no run-log entry for this version, and no line in it
   that says on which Macs Stems was tried.

With Stems on, always give `xcodebuild test` the option `-only-testing:HomeRecTests`. The
UI tests open the app itself, with Stems, on Home Rec Debug's own data folder.

#### An urgent fix before this release is out

Until the release branch is merged, Stems is off in `main`, and the normal flow is right.
Between the merge and the release, *the builder* makes the fix from the last release
instead, here 1.3.1, so that it can't carry Stems:

```bash
git fetch origin --tags
VERSION=1.3.2
git checkout -b "release/$VERSION" v1.3.1
```

Go on with step 1 after its first block, and with steps 2 to 4. In step 5, leave out
`git checkout main` and `git pull --ff-only`: the tag goes on this branch. Stay on it for
steps 6 and 7. Afterwards bring the fix into `main` with a pull request and **Create a
merge commit**, not Squash: the checks find the last release through it. It will have
conflicts: keep both parts of CHANGELOG and of the run log, with the higher version on
top, and `main`'s version numbers. The release with Stems then needs a new candidate.

## Rollback

If a release ships broken:

1. Remove the affected version's item from `public/appcast.xml` in
   `home-rec-site` and deploy the feed change. Fetch the live appcast with a
   cache-busting query string and confirm the withdrawn item is gone.
2. Mark the GitHub release as **Pre-release** so the website's `latest`
   download falls back to the previous release. The appcast's version-pinned
   enclosure is independent of that alias.
3. Ship the fix as a new release with a higher build number so Sparkle can
   update installations that received the withdrawn release.

### Turning Stems back

Stems is switched off in released builds. This section starts to apply with the
first release that offers a model. The general steps above stay true; this is
what they leave out, because Stems puts a second file on people's Macs.

There is **no remote switch**. Home Rec downloads a model and never asks about it
again. The only thing that can take a model away is an update that the person
installs.

#### Which of the two ways

| Has a release that offers a model been published? | Do this |
|---|---|
| No | [Call it off](#call-it-off), below |
| Yes, even for an hour | **Withdraw the model**, below. Leave `isShipping` at `true` |

⚠️ **Never go back to `isShipping = false` after a model was offered.** That build
makes nothing of Stems, its clean-up included (`StemsComposition.make`). The
model, the list of waiting recordings and the choice "on" all stay on the Mac.
Stems would then come back on by itself, with the old list, in the next build that
has it. **Reverting the commit that switched Stems on does the same**, and takes the
model off the list of shipped models as well.

#### Call it off

Only if no release that offers a model was ever published. Here that release is 1.4.0.
**Don't use GitHub's Revert button**: it takes back the whole release, not only Stems.
Run these one at a time, in the repository's folder.

If the version was tagged, delete the tag on GitHub. This prints `[deleted]`:

```bash
git push origin --delete v1.4.0
```

And on this Mac. This prints `Deleted tag 'v1.4.0'`:

```bash
git tag -d v1.4.0
```

Get the newest `main`. If the release branch isn't merged yet, use its name instead of `main`.
The last line is `Already up to date.` or says what changed:

```bash
git checkout main && git pull --ff-only
```

Work on a branch. This prints `Switched to a new branch`:

```bash
git checkout -b stems-off
```

Find the commit that switched Stems on. This prints one line, which begins with its number:

```bash
git log --oneline -1 -S"isShipping = true" -- HomeRec/HomeRec/Stems/StemsFeature.swift
```

Take that commit back, with its number in place of `NUMBER`. This prints `Revert` and its title:

```bash
git revert --no-edit NUMBER
```

Check. The last line is `All documented facts still hold.`:

```bash
scripts/check-docs.sh
```

If it says something else, or the revert said `CONFLICT`, as it does after an urgent fix,
stop and ask the builder. Otherwise send it. This prints an address: open it to make the
pull request, into the branch you started from:

```bash
git push -u origin stems-off
```

Then look yourself at `SECURITY.md`, `NOTICE` and `Credits.rtf`: nothing about the model
may be left. Take back the site's Privacy and Terms pages. The model's entry may stay in
the catalog.

#### Withdraw the model

*The owner* decides, publishes and answers mail. *The builder* prepares the change
and the checks.

1. **Owner: stop new installs.** Do steps 1 and 2 of the rollback above **for every
   release that offers this model**, not only the newest. New people then get the last
   release without it. Check: the site's download button gives that version. **Leave
   the model's file where it is.** *Minutes, plus the site's deploy.*
2. **Builder: change the catalog.** In `ModelCatalog.shipped`:
   - add the model's id to `revokedModelIDs`;
   - take its entry out of `entries`;
   - set `recommendedModelID` to `nil`, or to the replacement's id.

   Leaving the entry out is not enough. An installed model that isn't in
   `revokedModelIDs` stays in use. A replacement needs a **new id**, because an id
   is withdrawn with all its versions. *About an hour.*
3. **Builder: write what changed.** The release notes say that Stems was turned
   off, that waiting recordings won't be split, and that recordings and finished
   stems are untouched. If there is a replacement, they also say that people have
   to turn Stems on and agree to the terms again. Nothing checks these notes. **Keep** the lines in README,
   `SECURITY.md`, `NOTICE`, `Credits.rtf` and the Privacy page about the model and its
   download: older versions can still make it, and `check-docs.sh` asks for them. Keep
   README's "Removing the model" too. Without a replacement, take out README's other
   parts about Stems: they describe something this version doesn't have, and nothing
   notices. *Under an hour.*
4. **Builder: run the checks** in the next table. *One to two hours.*
5. **Owner: publish** the update with the per-release flow above, all ten steps. Say
   it on the release page of each withdrawn release too: people without automatic
   checks see nothing in the app. *Half a day if everything passes at once; plan for
   up to three days (a failed check, notarization, or the site's deploy).* With a
   replacement model, add the hardware days in
   [`manual-acceptance.md`](../manual-acceptance.md). If time is short, withdraw first
   and replace later.
6. **Both, from then on:** the id stays in `revokedModelIDs`, and `isShipping` stays
   `true`, in **every** later release. Some people skip updates, and the first one
   they do install has to do the clean-up.

The times are estimates, not measurements. After the first rehearsal, replace them
with what it took.

#### What a person sees

| Who | Sees |
|---|---|
| Installs the update, no replacement | "Split into Stems" is gone from the menu, and the Stems panel is gone from Settings. There is **no message in the app**; only the release notes say why. The model's files are deleted |
| Installs the update, with a replacement | Stems is off. Turning it on asks for the terms and downloads the new model |
| Had recordings waiting | They are not split. The recordings themselves are untouched |
| Has finished stems | They stay where they are |
| Hasn't updated | Nothing changes: the installed model goes on working |

How fast it reaches people: Home Rec looks for updates about once a day, for those
who allowed it. Others have to choose Check for Updates. An update waits for an open
recording, but not for a split. The clean-up runs at the first launch after the
update. With Stems on, it waits until no other copy of Home Rec is open.

*Known limit:* the clean-up runs only on a Mac that can split stems. If the same
Mac no longer can (Home Rec opened with Rosetta, or a later release that asks for
more memory or a newer macOS), Stems is hidden and the model isn't used, but its
files stay until the person deletes them.

#### How to check it

| Check | Passes when |
|---|---|
| `ModelManagerLifecycleTests` | `aRevokedModelIsDeletedAtLaunchAndNoLongerOffered` passes, with the rest of the suite |
| `scripts/check-docs.sh` | Every line under "Stems disclosure" is ok, with `isShipping` at `true` |
| By hand, on the candidate | On a Mac with the released version, the model installed, Stems on, one finished split and one recording waiting (unplug the charger, or turn on Low Power Mode): install the candidate **over** it and open it once. Then the four lines below |

- `ls ~/Library/Application\ Support/Home\ Rec/Models` no longer lists the id.
  The folder stays, with a hidden file of the terms that were agreed to.
- `defaults read com.mdebritto.HomeRec stemsEnabled` prints `0`.
- In the ••• menu, Report a Problem → Copy Diagnostic Report: under "Stems:" it says
  `Model: none, unavailable` and `Queue: 0 jobs`. With a replacement, the model line
  names the new one, `not installed`.
- The recordings and the finished stems folder are still there, and play.

After publishing, the owner does the same with the update installed through
**Check for Updates**, not from the DMG.

#### Two rules that no test can guard

The address, size and hash of a model are compiled into every version that offered
it. The file is on a host, where no test of ours looks.

1. **Never replace a file at an address that shipped.** Older versions check the
   file against the size and hash they know, so for them every download would fail
   from then on. A changed model gets a new address and a new id.
2. **Never take a file down before an update withdraws the model**, unless there is
   no choice. Deleting the release, its tag or its repository, or making the
   repository private, takes the file down too. After the update, people who haven't
   installed it still ask for the file, so leave it up as long as you can.

If there is no choice, such as a legal demand with a deadline, take the file down
first and go through the steps above at once. Taking it down stops new downloads and
nothing else: people see "Model not available" and "Check for an update to Home
Rec.", and that sentence is true only when the update exists. Models that are already
installed go on working. A host may take the file down itself, and may leave about
one business day to act. When a rights holder writes, the owner answers within one
business day.

## Notes

- The build script is idempotent. Re-running overwrites `dist/`. To preserve a
  prior artifact, copy `dist/HomeRec.dmg` aside before re-running.
- `dist/` is git-ignored. Artifacts only exist locally and on GitHub Releases.
- Signing identity and notarytool credentials never leave the Keychain.

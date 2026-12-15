---
name: packagebuilder
description: >
  Build, sign and verify macOS installer packages (.pkg) with PackageBuilder.app and its pkgbuilder CLI. Use when the user asks to create or edit a .pkgbld project, package a binary or app into a .pkg, verify payload artifacts before packaging, convert a Packages.app .pkgproj, export a standalone packaging script, or debug pkgbuild/productbuild/productsign/PackageInfo problems.
version: "1.0"
---

# PackageBuilder Skill

## What PackageBuilder is

PackageBuilder.app builds macOS installer packages from a declarative project
document. It replaces a hand-written `makepkg.sh` and the unmaintained
Packages.app, using Apple's own tools: `pkgbuild`, `productbuild`, `productsign`,
`pkgutil`, `codesign`, `lipo`.

It **does not build your product**. Artifacts arrive already built and already
signed, from whatever machine produced them; PackageBuilder verifies them, stages
them, and wraps them. It **ends at a signed package** - notarization belongs to
Notarize.app or `xcrun notarytool`.

## Drive it from the CLI

Everything below is done with the agent CLI inside the bundle, which calls the
same shared library code the GUI does:

```
<PackageBuilder.app>/Contents/Resources/Agents/pkgbuilder <command> [args]
```

stderr carries progress and diagnostics, stdout carries capturable results, and
the exit code is `0` ok / `2` warnings / `1` errors. The full reference is
`Contents/Resources/Agents/README.md` in the bundle - read it when you need a flag
you do not see here.

Inside an agent's command sandbox, run `pkgbuilder`, and any script it exported,
with the sandbox off. The OMC tools `pkgbuilder` drives write scratch files the
sandbox refuses, and the first write fails with "could not save the result plist
file" and "the document was not written". `pkgbuild` itself is refused the same
way, in a build and in an exported script.

**Read the schema before writing a document by hand.** It is a file you can open
directly, beside the tool:

```
<PackageBuilder.app>/Contents/Resources/Agents/packagebuilder-schema.jsonc
```

`pkgbuilder schema` prints that same file. It is commented pseudo-JSON - every key
with its type, its default, the constraint on it, and what goes wrong when it is
set incorrectly - so it is documentation to read, not a document to parse.

## The workflow that works

The examples below set `PB` to the copy in `/Applications`; point it at
whichever bundle you actually have, which during development is the one in the
source tree. The tool finds everything it needs relative to itself.

```sh
PB="/Applications/PackageBuilder.app/Contents/Resources/Agents/pkgbuilder"

# 1. Start a document. --name and --identifier are required.
DOC=$("$PB" new ~/widget.pkgbld \
        --name widget --identifier com.example.pkg.widget \
        --version 2.0 --min-os 12.0 \
        --artifacts-dir ~/build --output-dir ~/dist \
        --identity "Developer ID Installer: Example Inc (TEAMID)")

# 2. Add artifacts. The destination, mode and verify assertions are guessed
#    from the artifact's kind; the printed index is used in key paths below.
IDX=$("$PB" add-payload "$DOC" ~/build/widget)

# 3. Say what must be true of it.
"$PB" set "$DOC" "/COMPONENTS/0/PAYLOAD/$IDX/VERIFY/ARCHITECTURES" arm64,x86_64
"$PB" set "$DOC" "/COMPONENTS/0/PAYLOAD/$IDX/VERIFY/VERSION_FLAG" --version

# 4. Check the document, then check what a build would do.
"$PB" validate "$DOC"
"$PB" build "$DOC" --dry-run

# 5. Build.
PKG=$("$PB" build "$DOC")
"$PB" inspect "$PKG"
```

**Always run `--dry-run` before a real build.** It runs every judgement the build
makes - all preconditions, the real payload verify against the artifacts on disk,
and the real Distribution XML generation - and writes nothing. A dry run that
passes has exercised everything except the four Apple tools that produce bytes.

Give the dry run the same `--identity` the real build will get. Preconditions
run first, and on a document with signing enabled a missing identity stops the
run there - before the payload verify, which is the part worth knowing about.

## Rules that will bite you

1. **`MODE` is a string of octal digits, not a number.** `"0755"`, never `755`.
   The verifier catches this; a hand-written document that gets it wrong builds a
   package with the wrong permissions.
2. **Two payload destinations may not be equal, and one may not be a prefix of
   another.** Staging is a sequence of `ditto` calls, so a nested pair silently
   races. The preconditions refuse it.
3. **Every destination must be under `INSTALL_LOCATION`**, and both are written
   `~/...` in a package that installs for the user and never otherwise (see
   Installing for the user).
4. **`OVERWRITE_PERMISSIONS` must stay `false`** unless you know exactly why not.
   `pkgbuild` always writes `true`, which tells Installer to apply the payload's
   owner and mode to directories that *already exist* - with a payload under
   `/usr/local` that resets a Homebrew user's directories. PackageBuilder patches
   `PackageInfo` to force this back to `false`; do not undo it.
5. **`RELOCATABLE` must stay `false`** for bundles. A relocatable bundle makes
   Installer follow Spotlight to any existing copy of that bundle identifier - a
   stale copy in `~/Downloads` silently becomes the install target. `true` makes
   every top-level bundle in the component's payload relocatable, on any macOS
   (PackageBuilder writes the setting rather than leaving it to `pkgbuild`, whose
   default changed in macOS 27).
6. **`HOST_ARCHITECTURES` must not be empty.** `productbuild` refuses a document
   with an empty `hostArchitectures`, so the installer would run nowhere.
7. **`PACKAGE_NAME` must not contain a path separator.** It is a file name, not a
   path.
8. **`arm64e` is not `arm64`.** They are separate architectures, and asserting one
   does not accept the other.
9. **Nothing reaches the output folder under the document's package name unless
   it is signed and signature-checked**. An unsigned build from the
   CLI or from an exported script does land there, but with `-unsigned` before
   the extension (`widget_2.0-unsigned.pkg`), so a test package can never be
   mistaken for a release. In the window an
   unsigned build is an intermediate and stays in the scratch directory.
10. **One component covers more than it looks like it does.** With
    `INSTALL_LOCATION` `/` and absolute destinations, a single component already
    spans `/usr/local/bin`, `/Applications` and `/Library/Frameworks`. Add a
    second only when a part has to be separately selectable in the installer, or
    needs its own install scripts, `AUTH` or `RELOCATABLE`.
11. **Two components may not share an identifier, nor have identifiers differing
    only in punctuation.** `com.example.a-b` and `com.example.a_b` both reduce to
    one choice id and one package file name, so one would quietly overwrite the
    other. Rule 2 also holds across components: two of them may not install to
    the same path, or one inside another.
12. **A payload source may not be a symbolic link.** A package carries a copy
    of what a link points to, not the link, so a link from `/usr/local/bin` into
    `libexec` would ship a second copy of the binary. `add-payload`, the window
    and the build all refuse one. To put a tool on the `PATH` that lives in a
    folder with its resources, make the link in a postinstall script - see
    "A link on the PATH" below.

## The verify block is the point

Each payload entry carries a `VERIFY` block saying what must be true of that
artifact. This is where packaging catches mistakes that are otherwise invisible
until the notary service rejects the upload an hour later:

| Key | Catches |
|---|---|
| `ARCHITECTURES` | half the build used the wrong settings; a slice is missing |
| `SIGNED_BY` | an ad-hoc signature, or the wrong team's certificate |
| `HARDENED_RUNTIME` | `xcodebuild build` instead of `xcodebuild archive` |
| `SECURE_TIMESTAMP` | the same mistake; notarization rejects both |
| `VERSION_FLAG` | **a stale artifacts folder** - the one with no other symptom |

`SIGNED_BY` matches as a **prefix of the leaf certificate**, so
`"Developer ID Application"` accepts any Developer ID and a full identity string
accepts only that one.

`VERSION_FLAG` is opt-in per entry because a payload may legitimately carry a 1.0
helper beside a 2.2 app. When set, the artifact's reported version must equal
`PROJECT.VERSION`. A bundle answers from its `Info.plist`; a bare executable is run
with the flag, and only the first line of its **stdout** is read: a tool that
prints its version to stderr reports none.

Set these with `pkgbuilder set`, which validates the value:

```sh
"$PB" set "$DOC" /COMPONENTS/0/PAYLOAD/0/VERIFY/SIGNED_BY "Developer ID Application"
"$PB" set "$DOC" /COMPONENTS/0/PAYLOAD/0/VERIFY/HARDENED_RUNTIME true
"$PB" set "$DOC" /COMPONENTS/0/PAYLOAD/0/VERIFY/SECURE_TIMESTAMP true
```

For a plain resource file that asserts nothing, add it with `--no-verify`.

### Artifacts that arrive unsigned

A binary from `swift build`, or an app from `xcodebuild build` set to sign to run
locally, has no signature or only an ad-hoc one, and a `VERIFY` that asks for a
signature refuses it. Rather than signing the artifacts folder by hand, set a
`Developer ID Application` identity in the document (or for one run with
`build --application-identity`):

```sh
"$PB" set "$DOC" /SIGNING/APPLICATION_IDENTITY "Developer ID Application: Example Inc (TEAMID)"
```

The build then signs the **staged copy** of each such item, with the hardened
runtime and a secure timestamp, keeping any entitlements the ad-hoc signature
carried except `get-task-allow` (notarization refuses it), and checks the signed copy against its `VERIFY`. The artifacts folder is
never written to. Only an item that asks for a signature and has no certificate's
signature is touched; one signed with a certificate is verified as it is, even
when that fails. A single Mach-O file and any bundle with a `Contents/Info.plist`
(an `.app`, a `.plugin`, a `.bundle`) can be signed this way; a framework has to
arrive signed. The identity must be in this
machine's keychain, and signing needs the network for the timestamp.

## Paths and tokens

Paths in a document may use `${ARTIFACTS_DIR}`, `${PROJECT_DIR}`, `${NAME}`,
`${VERSION}` and `${DATE}`. A path under the artifacts folder is stored as
`${ARTIFACTS_DIR}/...` automatically, and that is what makes a document portable:
the same project builds on the machine where the artifacts actually land, with
`--artifacts-dir` pointing at them.

`${ARTIFACTS_DIR}` used in a document that has no artifacts folder set is a hard
error rather than an empty string - `${ARTIFACTS_DIR}/usr/local/bin/tool` would
otherwise collapse to `/usr/local/bin/tool`, which very likely exists and is the
*previously installed copy*.

## Reading a failure

- **"not built for arm64 - lipo reports [x86_64 arm64e]"** - the artifact is
  missing a slice, or the entry asserts the wrong name.
- **"signed without a secure timestamp"** / **"not signed with the hardened
  runtime"** - built with `xcodebuild build`; rebuild with `xcodebuild archive`.
- **"expected a signature from X, found nothing - the signature is ad-hoc"** - the
  machine that built it was missing its distribution signing settings.
- **"reports version 1.9, but this is being built as 2.0"** - the artifacts folder
  is stale. This is the failure with no other symptom; do not work around it by
  clearing `VERSION_FLAG`.
- **"destination is not under the install location"** - fix the destination, not
  the install location.
- **"the code signature does not verify"** on a fat binary - data was appended past
  the signed region, which a per-slice check does not see.

## More than one component

A document holds an array of components, and every one of them is built: one
`pkgbuild` run and one Distribution choice each. The window's Components tab has
a list of them; the CLI reaches the same ones from a script.

Each may carry a `VERSION` of its own. Empty means the project's, which is what
most projects want; set it when a part ships on its own schedule.

```sh
# A second part, separately selectable in the installer.
N=$("$PB" add-component "$DOC" --identifier com.example.pkg.cli --title "Command line tools")
"$PB" add-payload "$DOC" ~/build/widgetctl --component "$N"
"$PB" set "$DOC" /DISTRIBUTION/CUSTOMIZE allow          # or the choice list stays hidden
"$PB" set "$DOC" "/COMPONENTS/$((N - 1))/SELECTED" false  # ships unticked
```

`add-component` prints the number counting from 1, which is what
`--component` takes; key paths are 0-based, hence the `- 1`. `TITLE` and
`SELECTED` only show up in the installer when `CUSTOMIZE` is `allow` or
`always` - with the default `never` the choice list is not drawn at all.

## Installing for the user

A package can install into the home folder of whoever runs it, with no
administrator password - the right shape for a command-line tool that updates
often. Set `DISTRIBUTION.DOMAIN` to `"user"` (default `"system"`):

```sh
DOC=$("$PB" new ~/tool --name tool --identifier com.example.pkg.tool --domain user)
"$PB" add-payload "$DOC" build/tool       # destination guessed as ~/.local/bin/tool
```

- **Every path on the target is written `~/...`** - each `DESTINATION` and each
  `INSTALL_LOCATION` (`"~"` is the home folder itself). A system package may not
  use `~` at all. Both the build and `validate` refuse the wrong kind.
- **Every `AUTH` is `"User"`.** `"Root"` is refused; the Distribution says
  `auth="none"`.
- **Switching the domain moves defaults, not destinations.** `set
  /DISTRIBUTION/DOMAIN user` turns an install location of `/` into `~` and `Root`
  into `User`, then tells you how many destinations still need rewriting.
- **`INSTALL_LOCATION` takes tokens**, so a versioned layout works:
  `~/.local/share/tool/versions/${VERSION}`.
- **Check it with `installer -dominfo -pkg <pkg>`**, which prints
  `CurrentUserHomeDirectory` and installs nothing. Never test by installing into
  your own home folder from a script.

**Putting a folder on the user's PATH.** Do not write your own profile-editing
postinstall. Give the package a component with an empty payload and
`ADD_TO_PATH` set; PackageBuilder writes its postinstall and ships a tested
script that edits the right startup file for the user's shell, once, between
marker comments, and leaves alone a file that already mentions the folder.

```sh
N=$("$PB" add-component "$DOC" --identifier com.example.pkg.tool.path \
      --title "Add ~/.local/bin to your shell's PATH")
"$PB" set "$DOC" "/COMPONENTS/$((N - 1))/ADD_TO_PATH" "~/.local/bin"
"$PB" set "$DOC" /DISTRIBUTION/CUSTOMIZE allow     # so the user can untick it
```

It needs `DOMAIN` `user`, the component's `INSTALL_LOCATION` `~`, and no
`POSTINSTALL` of its own. A component with no payload is otherwise refused unless
it has a `PREINSTALL` or `POSTINSTALL`; one that only runs scripts is built with
`pkgbuild --nopayload` and leaves no receipt.

## A link on the PATH

A tool that reads resource bundles next to it installs as a folder, such as
`/usr/local/libexec/widget/`, and a link `/usr/local/bin/widget` puts it on the
`PATH`. The link cannot be a payload item (rule 12). Make it in a postinstall
script instead, kept beside the document:

```sh
#!/bin/sh
# postinstall - link the tool onto the PATH. $3 is the volume being installed on.
bin_dir="$3/usr/local/bin"
link="$bin_dir/widget"
/bin/mkdir -p "$bin_dir" || exit 1
if [ -e "$link" ] && [ ! -L "$link" ]; then
    printf 'Leaving %s alone: it is a real file, not a link\n' "$link" >&2
    exit 0
fi
/bin/ln -sfn ../libexec/widget/widget "$link"
```

```sh
"$PB" set "$DOC" /COMPONENTS/0/POSTINSTALL '${PROJECT_DIR}/scripts/postinstall'
```

- Use `"$3"`, never a bare `/usr/local/bin`: the user may install on another
  volume.
- `/usr/local/bin` does not exist on every Mac, so create it.
- Do not replace a real file someone else put there. A stale link from an
  earlier version is replaced, which is what `-sfn` is for.
- The target is relative, so the link still works on another volume.
- Installer does not record the link in the package receipt, so
  `pkgutil --files` does not list it. An uninstall has to remove it by name.
- In a package that installs for the user, the link goes in the home folder,
  such as `~/.local/bin`, and the script finds that folder from `"$2"`: where
  Installer put the component, which is the home folder itself when
  `INSTALL_LOCATION` is `~`. To also put that folder on the user's `PATH`, use
  `ADD_TO_PATH` (see Installing for the user).

## Other things it does

```sh
# Convert an old Packages.app project.
"$PB" import-pkgproj old.pkgproj new.pkgbld

# Write a self-contained /bin/sh script that reproduces this package with no
# dependency on PackageBuilder - for a CI machine with no GUI session.
"$PB" export-script "$DOC" makepkg.sh
sh makepkg.sh --version 2.1 --artifacts-dir ./build --output-dir ./dist

# Installer resources stored as ${PROJECT_DIR}/... are read from the folder
# holding the script, so keep resources/ beside it. --project-dir points
# somewhere else.

# Look inside a built package.
"$PB" inspect dist/widget_2.0.pkg

# Recover a document from a built package. Everything comes back except the
# payload sources, which arrive as ${ARTIFACTS_DIR} placeholders - set the
# artifacts folder before building.
"$PB" import-pkg dist/widget_2.0.pkg recovered.pkgbld
"$PB" set recovered.pkgbld /PROJECT/ARTIFACTS_DIR ./build
```

## Notarization

PackageBuilder stops at a signed package. Then either:

```sh
xcrun notarytool submit "$PKG" --keychain-profile <profile> --wait
xcrun stapler staple "$PKG"
```

or hand it to Notarize.app with **Sign before submitting turned off**, so it
verifies the existing signature rather than replacing it.

## Editing a document without the CLI

Prefer `pkgbuilder set` - it knows every key's type and rejects the rest. If you
must edit the JSON directly, run `pkgbuilder validate` afterward: the failure mode
of a hand-edited document is usually a wrong type or a misspelled key, which the
app silently ignores rather than reporting.

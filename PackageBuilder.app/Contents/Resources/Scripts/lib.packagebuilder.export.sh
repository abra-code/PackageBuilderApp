#!/bin/sh
# lib.packagebuilder.export.sh - write the standalone packaging script
#
# The app writes a self-contained /bin/sh script that reproduces the current
# document's package with no dependency on PackageBuilder. The reason this
# project exists is that a GUI tool stopped being maintained and took a release
# workflow with it; a document that can regenerate its own packaging script is
# not exposed to that failure again, and it puts the same packaging step on a
# CI machine with no GUI session.
#
# Sourced after lib.packagebuilder.sh and lib.packagebuilder.build.sh: the
# values come from the model accessors, and the emitted pipeline is a
# transcription of the build library's stages - which is what that file's
# header promises, and why the two must be changed together.
#
# The emitted script targets macOS /bin/sh and uses only tools present on every
# Mac: pkgbuild, productbuild, productsign, pkgutil, codesign, lipo, ditto,
# plutil. Not plister - that is an OMC tool, and the whole point is having no
# dependency on this app.
#
# plutil and not PlistBuddy, on purpose. PlistBuddy's "Set" fails on a key that
# is not there, and pkgbuild --analyze leaves BundleIsRelocatable out for a
# bundle it does not consider relocatable - a SwiftPM resource bundle, for one -
# so every export of such a payload failed while the in-app build of the same
# document, whose plister "set" creates the key, succeeded. plutil's "-replace"
# creates a missing key the same way. Its "-extract ... raw" needs macOS 12,
# which is below what the app itself requires.
#
# POSIX sh only, here and in what is emitted. Validate with "sh -n".

# Print a value single-quoted for sh, safe for any content: quotes are closed
# around every embedded quote. This is what makes the generator immune to a
# document value that contains sh syntax - the title "Rock & Roll's $(rm)" is
# data, and stays data.
sh_quote() {
    printf "'%s'" "$(str_replace "$1" "'" "'\\''")"
}

# Print a value fit to sit inside a "#" comment line: everything from the first
# line break onward is dropped, and an ellipsis says so.
#
# This is the one place a document value is not quoted, because a comment has
# no quoting - and a newline in a value therefore ends the comment and makes
# every following line top-level code in the exported script. "sh -n" cannot
# catch it: what it produces is valid shell, which is exactly the problem. The
# reachable chain was a hostile .pkgproj imported and then exported, and an
# artifacts folder whose directory name contains a newline reaches it with no
# import at all, since mkdir accepts one. Found in review, 2026-08-07.
comment_safe() {
    local text="$1"
    # A real newline to compare against. Command substitution strips trailing
    # newlines, so "$(printf '\n')" is the empty string and a pattern built
    # from it matches everything - the sentinel character is what survives the
    # stripping and is then removed.
    local newline="$(printf '\nx')"
    newline="${newline%x}"
    case "$text" in
        *"$newline"*)
            printf '%s ...' "$(printf '%s' "$text" | /usr/bin/head -n 1)"
            return 0
            ;;
    esac
    # A lone carriage return does not end a comment, but it does overwrite the
    # line on a terminal, which is its own way of lying about what is in a file.
    printf '%s' "$(printf '%s' "$text" | /usr/bin/tr -d '\r')"
}

# Print the sh expression that names a stored value when the exported script
# runs: the value single-quoted, with ${ARTIFACTS_DIR}, ${NAME}, ${VERSION},
# ${DATE} and ${PROJECT_DIR} become splices of the runtime variables, so
# --artifacts-dir and --version reach every value that used a token.
emit_runtime_text() {
    local stored="$1"
    case "$stored" in
        '') printf "''"; return 0 ;;
        *'${'*) ;;
        *) printf '%s' "$(sh_quote "$stored")"; return 0 ;;
    esac
    local expression="$(sh_quote "$stored")"
    expression="$(str_replace "$expression" '${ARTIFACTS_DIR}' "'\"\$artifacts_dir\"'")"
    expression="$(str_replace "$expression" '${NAME}' "'\"\$project_name\"'")"
    expression="$(str_replace "$expression" '${VERSION}' "'\"\$package_version\"'")"
    expression="$(str_replace "$expression" '${DATE}' "'\"\$build_date\"'")"
    expression="$(str_replace "$expression" '${PROJECT_DIR}' "'\"\$project_dir\"'")"
    printf '%s' "$expression"
}

# Emit one line of the Distribution XML as a statement appending to the file.
#
# The line goes through "printf '%s'" rather than being the format itself: a
# document value containing a percent sign - "50% off" in a title - would
# otherwise be read as a format specification and either vanish or consume the
# next argument.
emit_xml_line() {
    printf 'printf %s %s >> "$dist_xml"\n' "'%s'" "$(sh_quote "$1
")"
}

# The same, for values that name paths: a token-free value is additionally
# frozen to the absolute path the document resolves to now, so a
# document-relative source still works when the script runs from anywhere.
emit_runtime_path() {
    local stored="$1"
    case "$stored" in
        '') printf "''"; return 0 ;;
        # ${ARTIFACTS_DIR} and ${PROJECT_DIR} expand to absolute paths at run
        # time, and an absolute value stays itself, so both are emitted as they
        # stand.
        '${ARTIFACTS_DIR}'*|'${PROJECT_DIR}'*|/*)
            emit_runtime_text "$stored"
            return 0
            ;;
        # A relative value that still carries a token cannot be absolutized
        # here - part of it does not exist until the script runs - so the
        # project folder is prepended at run time instead. Without this, a
        # source like "build/${NAME}" would resolve against whatever directory
        # the exported script was run from, silently naming a different file.
        # Found in review, 2026-08-07.
        *'${'*)
            printf '"$project_dir"/%s' "$(emit_runtime_text "$stored")"
            return 0
            ;;
    esac
    printf '%s' "$(sh_quote "$(absolutize "$stored" "$(document_dir)")")"
}

# Write the packaging script for the current document to the named path.
# Returns non-zero when the file could not be written; content problems are the
# caller's to catch with "sh -n" on the result.
write_packaging_script() {
    local script_path="$1"

    local name="$(model_get /PROJECT/NAME)"
    local version="$(model_get /PROJECT/VERSION)"
    local min_os="$(model_get /PROJECT/MIN_OS_VERSION)"
    local title="$(model_get /DISTRIBUTION/TITLE)"
    [ -n "$title" ] || title="$name"
    local customize="$(model_get /DISTRIBUTION/CUSTOMIZE)"
    [ -n "$customize" ] || customize="never"
    local architectures="$(host_architectures_attr)"
    local require_scripts=false
    [ "$(model_get_bool /DISTRIBUTION/REQUIRE_SCRIPTS)" != "1" ] || require_scripts=true
    local signing_on="$(model_get_bool /SIGNING/ENABLED)"

    # Set once per iteration of the component loops below.
    local component_index identifier install_location auth choice_id
    local domain_problem
    local overwrite relocatable preinstall postinstall entry_count
    local component_root component_basename component_label add_to_path
    local component_scripts
    # Set only when the document signs artifacts.
    local delimiter_lines
    local component_own_version version_expression
    local total_components="$(component_count)"
    local identity="$(model_get /SIGNING/INSTALLER_IDENTITY)"
    local application_identity="$(model_get /SIGNING/APPLICATION_IDENTITY)"
    local artifacts="$(artifacts_dir_abs)"
    local output_dir="$(output_dir_abs)"
    local name_pattern="$(model_get /PROJECT/PACKAGE_NAME)"
    [ -n "$name_pattern" ] || name_pattern='${NAME}_${VERSION}.pkg'

    # Whether any stored path leans on the artifacts folder, so the emitted
    # script can insist on --artifacts-dir instead of collapsing the token to
    # "/..." - which very likely exists and is the previously installed copy,
    # the exact stale-artifact trap.
    local needs_artifacts=0
    # Set once per iteration of the loops below.
    local index stored pair model_key
    component_index=0
    while [ "$component_index" -lt "$total_components" ]; do
        entry_count="$(payload_count "$component_index")"
        index=0
        while [ "$index" -lt "$entry_count" ]; do
            case "$(payload_get "$index" SOURCE "$component_index")" in
                *'${ARTIFACTS_DIR}'*) needs_artifacts=1 ;;
            esac
            index=$((index + 1))
        done
        # A component script may lean on it too, and a document whose only
        # ${ARTIFACTS_DIR} use was a preinstall path exported a script that
        # collapsed the token instead of insisting on the folder.
        case "$(component_get PREINSTALL "$component_index")$(component_get POSTINSTALL "$component_index")" in
            *'${ARTIFACTS_DIR}'*) needs_artifacts=1 ;;
        esac
        component_index=$((component_index + 1))
    done
    for pair in $DISTRIBUTION_RESOURCE_KINDS; do
        model_key="${pair%%:*}"
        case "$(model_get "/DISTRIBUTION/RESOURCES/$model_key")" in
            *'${ARTIFACTS_DIR}'*) needs_artifacts=1 ;;
        esac
    done
    {
        # --- Header and configuration -----------------------------------------
        printf '#!/bin/sh\n'
        printf '# %s - build and sign the %s installer package\n' \
            "$(comment_safe "$(/usr/bin/basename "$script_path")")" "$(comment_safe "$name")"
        printf '#\n'
        printf '# Written by PackageBuilder.app from "%s" on %s.\n' \
            "$(comment_safe "$(document_name)")" "$(/bin/date '+%Y-%m-%d')"
        printf '#\n'
        printf '%s\n' '# Self-contained: Apple'\''s command line tools are the only requirement, so'
        printf '%s\n' '# this same step runs on a CI machine with no GUI session. The pipeline is a'
        printf '%s\n' '# transcription of the app'\''s own: verify the payload, stage it, pkgbuild,'
        printf '%s\n' '# patch PackageInfo, productbuild, productsign, and land the signed package'
        printf '%s\n' '# in the output folder. It ends at a signed package: notarization is a'
        printf '%s\n' '# separate step, and the command to run is printed at the end.'
        printf '#\n'
        if [ "$(install_domain)" = "user" ]; then
            printf '%s\n' '# The package installs for the user who runs it, into their home folder,'
            printf '%s\n' '# with no administrator password. Its install locations and destinations'
            printf '%s\n' '# below are relative to that home folder: "/.local/bin" is ~/.local/bin.'
            printf '#\n'
        fi
        printf '%s\n' '# Usage: sh '"$(comment_safe "$(/usr/bin/basename "$script_path")")"' [options]'
        printf '#   --version <v>        Package version. Default: %s\n' "$(comment_safe "$version")"
        printf '#   --artifacts-dir <d>  Where the payload artifacts are. Default: %s\n' "$(comment_safe "${artifacts:-(not set - required)}")"
        printf '#   --output-dir <d>     Where the signed package lands. Default: %s\n' "$(comment_safe "${output_dir:-(not set - required)}")"
        printf '#   --identity <i>       Installer signing identity. Default: %s\n' "$(comment_safe "${identity:-(none)}")"
        printf '%s\n' '#   --application-identity <i>'
        printf '#                        Developer ID Application identity that signs the staged\n'
        printf '#                        copy of an item with no signature. Default: %s\n' "$(comment_safe "${application_identity:-(none - such items are refused)}")"
        printf '%s\n' '#   --project-dir <d>    Folder the installer resources are read from.'
        printf '%s\n' '#                        Default: the folder holding this script.'
        printf '%s\n' '#   --unsigned           Skip the identity check and productsign; the result is a'
        printf '%s\n' '#                        test-only package that macOS will not install elsewhere.'
        printf '%s\n' '#   -h, --help           Show this help.'
        printf '\n'
        printf 'set -u\n'
        printf '\n'
        printf '# --- The document, frozen at export time --------------------------------------\n'
        printf 'project_name=%s\n' "$(sh_quote "$name")"
        printf 'package_version=%s\n' "$(sh_quote "$version")"
        printf 'installer_identity=%s\n' "$(sh_quote "$identity")"
        printf 'application_identity=%s\n' "$(sh_quote "$application_identity")"
        printf 'artifacts_dir=%s\n' "$(sh_quote "$artifacts")"
        printf 'output_dir=%s\n' "$(sh_quote "$output_dir")"
        # Derived from the script rather than frozen at export time. ${PROJECT_DIR}
        # is the portable way to store an installer resource, and baking this
        # machine's path here would throw that away the moment the script is
        # exported: the generated script is self-contained and travels with the
        # project, so the folder holding it is the project folder. --project-dir
        # overrides for a script kept somewhere else.
        printf '%s\n' 'project_dir="$(cd "$(/usr/bin/dirname "$0")" 2>/dev/null && pwd)"'
        printf '%s\n' '[ -n "$project_dir" ] || project_dir="$(pwd)"'
        printf 'do_codesign=%s\n' "$(sh_quote "$signing_on")"
        printf 'needs_artifacts=%s\n' "$needs_artifacts"
        printf 'build_date="$(/bin/date +%%Y-%%m-%%d)"\n'
        printf '\n'

        # --- Static helpers ----------------------------------------------------
        /bin/cat <<'PB_HELPERS'
# fail_hint, when set, is said under the error: what would have fixed it.
fail_hint=""
fail() {
    printf '\nERROR: %s\n' "$*" >&2
    [ -z "$fail_hint" ] || printf '       %s\n' "$fail_hint" >&2
    exit 1
}

announce() {
    printf '\n== %s ==\n' "$*"
}

require_option_value() {
    case "$2" in
        ''|-*) fail "$1 requires a value, got: '$2'" ;;
    esac
}

# A relative flag value is resolved against the caller's directory.
invocation_dir="$(pwd)"
absolute_path() {
    case "$1" in
        /*) printf '%s' "$1" ;;
        *) printf '%s/%s' "$invocation_dir" "$1" ;;
    esac
}

usage() {
    /usr/bin/sed -n '2,/^$/p' "$0" | /usr/bin/sed 's/^#//; s/^ //'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --version)       require_option_value "$1" "${2-}"; package_version="$2"; shift 2 ;;
        --artifacts-dir) require_option_value "$1" "${2-}"; artifacts_dir="$(absolute_path "$2")"; shift 2 ;;
        --output-dir)    require_option_value "$1" "${2-}"; output_dir="$(absolute_path "$2")"; shift 2 ;;
        --project-dir)   require_option_value "$1" "${2-}"; project_dir="$(absolute_path "$2")"; shift 2 ;;
        --identity)      require_option_value "$1" "${2-}"; installer_identity="$2"; do_codesign=1; shift 2 ;;
        --unsigned)      do_codesign=0; shift ;;
        --application-identity) require_option_value "$1" "${2-}"; application_identity="$2"; shift 2 ;;
        -h|--help)       usage; exit 0 ;;
        *)               usage >&2; fail "Unknown option: $1" ;;
    esac
done

# The same value rules the app enforces: these are
# spliced into a filename and into XML, so they are constrained before they go
# anywhere.
case "$project_name" in
    ''|*[!A-Za-z0-9._-]*) fail "Project name '$project_name' is not usable in a filename" ;;
esac
case "$package_version" in
    ''|[!0-9]*) fail "Version '$package_version' must start with a digit" ;;
esac
case "$package_version" in
    *[!0-9A-Za-z.+_-]*) fail "Version '$package_version' may hold only letters, digits, . + _ or -" ;;
esac

if [ "$needs_artifacts" = "1" ] && [ -z "$artifacts_dir" ]; then
    fail "The payload references its artifacts folder - pass --artifacts-dir"
fi
[ -n "$output_dir" ] || fail "No output folder - pass --output-dir"

if [ "$do_codesign" = "1" ]; then
    [ -n "$installer_identity" ] || fail "No signing identity - pass --identity, or --unsigned for a test build"
    case "$(/usr/bin/security find-identity -p basic -v 2>/dev/null)" in
        *"$installer_identity"*) ;;
        *) fail "Identity not in this keychain: $installer_identity" ;;
    esac
fi
# The one that signs staged artifacts, looked up where codesign looks for it.
if [ -n "$application_identity" ]; then
    case "$(/usr/bin/security find-identity -p codesigning -v 2>/dev/null)" in
        *"\"$application_identity\""*) ;;
        *) fail "Application identity not in this keychain: $application_identity" ;;
    esac
fi

staging_dir="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/makepkg-XXXXXXXX")" || fail "mktemp failed"
cleanup() { /bin/rm -rf "$staging_dir"; }
trap cleanup EXIT

component_dir="$staging_dir/component"
# Every destination staged so far, normalized - read back by stage_entry's
# nesting check. Inside the scratch, so it goes away with the trap.
# Shared by every component, deliberately: two components installing to one
# path, or one inside another, is refused here for the same reason it is refused
# within a single component. The two component packages are built independently
# and nothing downstream objects - the later one just wins at install time.
staged_destinations="$staging_dir/staged_destinations"
/bin/mkdir -p "$component_dir" || fail "Could not create the staging directory"

# --- Verify -------------------------------------------------------------------
# The checks the document asserts about each artifact, transcribed from the
# app's verify stage. The messages name the mistake, not the symptom: a binary
# from "xcodebuild build" is signed with --timestamp=none and no hardened
# runtime, one from a machine missing its distribution xcconfig is ad-hoc
# signed, and a stale artifacts folder has no symptom at all except the
# version cross-check.

# The bundle's Info.plist, or nothing. A .framework is a versioned bundle and
# keeps its Info.plist under Versions/<v>/Resources with no Contents directory
# at all, so a Contents-only test reports that a framework is not a bundle and
# every check the entry asserts is silently skipped.
info_plist_of() {
    [ -d "$1" ] || return 1
    if [ -f "$1/Contents/Info.plist" ]; then printf '%s/Contents/Info.plist' "$1"; return 0; fi
    # Current first, so a framework with several versions answers for the one
    # it publishes.
    for ip_candidate in "$1"/Versions/Current/Resources/Info.plist \
                        "$1"/Versions/*/Resources/Info.plist \
                        "$1"/Resources/Info.plist "$1"/Info.plist; do
        if [ -f "$ip_candidate" ]; then printf '%s' "$ip_candidate"; return 0; fi
    done
    return 1
}

executable_of() {
    if [ -f "$1" ]; then printf '%s' "$1"; return 0; fi
    exe_info="$(info_plist_of "$1")" || return 1
    exe_name="$(/usr/bin/plutil -extract CFBundleExecutable raw -expect string "$exe_info" 2>/dev/null)" || exe_name=""
    if [ -z "$exe_name" ]; then
        exe_name="$(/usr/bin/basename "$1")"
        exe_name="${exe_name%.*}"
    fi
    # Contents/MacOS for an ordinary bundle; for a framework the executable
    # sits in the version directory beside Resources, which is two levels up
    # from the Info.plist.
    exe_version_dir="$(/usr/bin/dirname "$(/usr/bin/dirname "$exe_info")")"
    for exe_candidate in "$1/Contents/MacOS/$exe_name" \
                         "$exe_version_dir/$exe_name" \
                         "$1/$exe_name"; do
        if [ -f "$exe_candidate" ]; then printf '%s' "$exe_candidate"; return 0; fi
    done
    return 1
}

# codesign report for one slice ("" = whatever codesign picks) into $1.
# verify first: what --display prints about a signature that does not validate
# is not evidence of anything.
check_signature() {
    sig_report="$1"; sig_path="$2"; sig_arch="$3"; sig_label="$4"
    sig_signed_by="$5"; sig_hardened="$6"; sig_timestamp="$7"
    if [ -n "$sig_arch" ]; then
        /usr/bin/codesign --verify --strict --verbose=2 --arch "$sig_arch" "$sig_path" >"$sig_report" 2>&1 \
            || fail "$sig_label: the code signature does not verify: $(/bin/cat "$sig_report")"
        /usr/bin/codesign --display --verbose=4 --arch "$sig_arch" "$sig_path" >"$sig_report" 2>&1 \
            || fail "$sig_label: codesign could not read the signature"
    else
        /usr/bin/codesign --verify --strict --verbose=2 "$sig_path" >"$sig_report" 2>&1 \
            || fail "$sig_label: the code signature does not verify: $(/bin/cat "$sig_report")"
        /usr/bin/codesign --display --verbose=4 "$sig_path" >"$sig_report" 2>&1 \
            || fail "$sig_label: codesign could not read the signature"
    fi
    if [ -n "$sig_signed_by" ]; then
        # The leaf certificate only, as a prefix, exactly as the app matches it.
        found_authority="$(/usr/bin/sed -n 's/^Authority=//p' "$sig_report" | /usr/bin/head -n 1)"
        case "$found_authority" in
            "$sig_signed_by"*) ;;
            *) fail "$sig_label: expected a signature from '$sig_signed_by', found ${found_authority:-nothing - the signature is ad-hoc}" ;;
        esac
    fi
    if [ "$sig_timestamp" = "1" ] && ! /usr/bin/grep -q '^Timestamp=' "$sig_report"; then
        fail "$sig_label: signed without a secure timestamp - notarization will reject it. A binary built with 'xcodebuild build' is signed this way; rebuild with 'xcodebuild archive'."
    fi
    if [ "$sig_hardened" = "1" ]; then
        case "$(/usr/bin/grep '^CodeDirectory ' "$sig_report" | /usr/bin/head -n 1)" in
            *"(runtime)"*|*"(runtime,"*|*",runtime)"*|*",runtime,"*) ;;
            *) fail "$sig_label: not signed with the hardened runtime - notarization will reject it. Rebuild with 'xcodebuild archive', or sign with codesign --options runtime." ;;
        esac
    fi
}

# check_artifact_signature <path> <label> <signed_by> <hardened> <timestamp>
#
# Every slice, as the app checks it. Used on a source by verify_entry and on a
# signed copy by stage_entry.
check_artifact_signature() {
    c_path="$1"; c_label="$2"
    c_report="$staging_dir/codesign.txt"
    c_executable="$(executable_of "$c_path")" || c_executable=""
    c_slices=""
    [ -z "$c_executable" ] || c_slices="$(/usr/bin/lipo -archs "$c_executable" 2>/dev/null)" || c_slices=""
    case "$c_slices" in
        *' '*) ;;
        *) c_slices="" ;;
    esac
    if [ -z "$c_slices" ]; then
        check_signature "$c_report" "$c_path" "" "$c_label" "$3" "$4" "$5"
        return 0
    fi
    # The whole file first, then every slice: an --arch pass validates the slice
    # it is aimed at and nothing else, so data appended after the signed region
    # passes every per-slice check and is refused only by the whole-file strict
    # validation.
    /usr/bin/codesign --verify --strict --verbose=2 "$c_path" >"$c_report" 2>&1 \
        || fail "$c_label: the code signature does not verify: $(/bin/cat "$c_report")"
    set -f
    for c_arch in $c_slices; do
        set +f
        check_signature "$c_report" "$c_path" "$c_arch" "$c_label" "$3" "$4" "$5"
        set -f
    done
    set +f
}

# --- Signing what arrives unsigned -------------------------------------------
# The app's staging step, transcribed. With an application identity, an item
# whose assertions ask for a signature, and that has a slice with no
# certificate's signature - none at all, or the ad-hoc one the linker writes - is signed as
# a staged copy with the hardened runtime and a secure timestamp, then checked
# against those assertions. The artifacts folder is only ever read.

# is_signable <path>: a Mach-O file, or a bundle with a Contents/Info.plist - an
# app, a plug-in, a loadable bundle - but not a framework.
is_signable() {
    g_executable="$(executable_of "$1")" || return 1
    /usr/bin/lipo -archs "$g_executable" >/dev/null 2>&1 || return 1
    [ -f "$1" ] && return 0
    case "${1%/}" in
        *.framework) return 1 ;;
        *) [ -d "$1" ] && [ -f "$1/Contents/Info.plist" ] ;;
    esac
}

# lacks_certificate <path>: succeeds when some slice has no certificate's
# signature.
lacks_certificate() {
    l_executable="$(executable_of "$1")" || l_executable=""
    l_slices=""
    [ -z "$l_executable" ] || l_slices="$(/usr/bin/lipo -archs "$l_executable" 2>/dev/null)" || l_slices=""
    case "$l_slices" in
        *' '*) ;;
        *) l_slices="native" ;;
    esac
    l_report="$staging_dir/codesign-probe.txt"
    set -f
    for l_arch in $l_slices; do
        set +f
        if [ "$l_arch" = "native" ]; then
            /usr/bin/codesign --display --verbose=4 "$1" >"$l_report" 2>&1
        else
            /usr/bin/codesign --display --verbose=4 --arch "$l_arch" "$1" >"$l_report" 2>&1
        fi
        l_status=$?
        l_unsigned="$(/usr/bin/grep -c 'code object is not signed at all' "$l_report")"
        l_authority="$(/usr/bin/grep -c '^Authority=' "$l_report")"
        [ "$l_unsigned" = "0" ] || return 0
        if [ "$l_status" = "0" ] && [ "$l_authority" = "0" ]; then
            return 0
        fi
        set -f
    done
    set +f
    return 1
}

# sign_staged <path> <label>
#
# Signing replaces a signature, so what the old one carried is handed back: its
# entitlements, and a bare executable's identifier (one with no signature is
# named after itself). A bundle goes through the signer written out below, which
# signs its nested code inside out.
sign_staged() {
    t_entitlements="$staging_dir/sign-entitlements.plist"
    t_details="$staging_dir/sign-details.txt"
    t_log="$staging_dir/sign.txt"
    /bin/rm -f "$t_entitlements"
    /usr/bin/codesign --display --verbose=2 --entitlements - --xml "$1" >"$t_entitlements" 2>"$t_details"
    [ -s "$t_entitlements" ] || /bin/rm -f "$t_entitlements"
    # Except get-task-allow, a debug build's, which the notary service refuses.
    [ ! -f "$t_entitlements" ] || /usr/bin/plutil -remove 'com\.apple\.security\.get-task-allow' "$t_entitlements" >/dev/null 2>&1
    if [ -d "$1" ]; then
        [ -f "$staging_dir/codesign_applet.sh" ] \
            || fail "$2 is a bundle with no signature, and this script was exported from a document with no application identity, so it has no signer for bundles. Export it again after choosing one, or sign $2 before running this script."
        if [ -f "$t_entitlements" ]; then
            /bin/sh "$staging_dir/codesign_applet.sh" --brief --no-entitlements-search "$1" "$application_identity" "$t_entitlements" >"$t_log" 2>&1
        else
            /bin/sh "$staging_dir/codesign_applet.sh" --brief --no-entitlements-search "$1" "$application_identity" >"$t_log" 2>&1
        fi
        t_status=$?
        # The signer registers what it signed with Launch Services, which is
        # wrong for a copy in a scratch folder.
        /System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister -u "$1" >/dev/null 2>&1
        [ "$t_status" = "0" ] || fail "Could not sign $2 with $application_identity: $(/bin/cat "$t_log")"
        return 0
    fi
    t_identifier="$(/usr/bin/sed -n 's/^Identifier=//p' "$t_details" | /usr/bin/head -n 1)"
    [ -n "$t_identifier" ] || t_identifier="$(/usr/bin/basename "$1")"
    /bin/chmod u+w "$1"
    if [ -f "$t_entitlements" ]; then
        /usr/bin/codesign --force --options runtime --timestamp --identifier "$t_identifier" \
            --entitlements "$t_entitlements" --sign "$application_identity" "$1" >"$t_log" 2>&1
    else
        /usr/bin/codesign --force --options runtime --timestamp --identifier "$t_identifier" \
            --sign "$application_identity" "$1" >"$t_log" 2>&1
    fi
    t_status=$?
    [ "$t_status" = "0" ] || fail "Could not sign $2 with $application_identity: $(/bin/cat "$t_log")"
}

# verify_entry <source> <archs> <signed_by> <hardened> <timestamp> <version_flag>
verify_entry() {
    v_source="$1"; v_archs="$2"; v_signed_by="$3"
    v_hardened="$4"; v_timestamp="$5"; v_version_flag="$6"
    v_label="$(/usr/bin/basename "$v_source")"
    # The app's rule, transcribed: a link would be staged as a copy of what it
    # points to, so it is refused before -e, which follows it. Every trailing
    # slash is dropped, as the app does: "[ -L link/ ]" follows the link.
    v_link="$v_source"
    while [ "$v_link" != "/" ] && [ "${v_link%/}" != "$v_link" ]; do v_link="${v_link%/}"; done
    [ ! -L "$v_link" ] || fail "$v_label is a symbolic link: $v_source - point the source at what it links to, or make the link in a postinstall script"
    [ -e "$v_source" ] || fail "$v_label is not on disk: $v_source"
    [ -r "$v_source" ] || fail "$v_label cannot be read: $v_source"

    if [ -z "$v_archs" ] && [ -z "$v_signed_by" ] && [ "$v_hardened" != "1" ] \
        && [ "$v_timestamp" != "1" ] && [ -z "$v_version_flag" ]; then
        printf '  %s: nothing asserted, nothing checked\n' "$v_label"
        return 0
    fi

    v_executable="$(executable_of "$v_source")" || v_executable=""

    if [ -n "$v_archs" ]; then
        [ -n "$v_executable" ] || fail "$v_label: no Mach-O executable to read architectures from"
        v_found="$(/usr/bin/lipo -archs "$v_executable" 2>/dev/null)" || v_found=""
        # Globbing off around the loop: architecture names are bare tokens, but
        # a glob character in a hand-edited list would otherwise produce one
        # refusal per matching filename in the working directory.
        set -f
        for v_arch in $v_archs; do
            case " $v_found " in
                *" $v_arch "*) ;;
                *) set +f; fail "$v_label: not built for $v_arch - lipo reports [$v_found]. arm64e is a separate architecture, not a superset of arm64." ;;
            esac
        done
        set +f
        printf '  %s: built for %s\n' "$v_label" "$v_found"
    fi

    if [ -n "$v_signed_by" ] || [ "$v_hardened" = "1" ] || [ "$v_timestamp" = "1" ]; then
        if [ -n "$application_identity" ] && is_signable "$v_source" && lacks_certificate "$v_source"; then
            # Signed later, as a staged copy, and checked then. Whether the
            # identity is one the entry accepts is known now, before anything
            # is signed.
            if [ -n "$v_signed_by" ]; then
                case "$application_identity" in
                    "$v_signed_by"*) ;;
                    *) fail "$v_label: it would be signed with '$application_identity', but it has to be signed by '$v_signed_by'" ;;
                esac
            fi
            printf '  %s: no signature of its own - the staged copy will be signed with %s\n' "$v_label" "$application_identity"
        else
            # Said only where signing the staged copy would have fixed it.
            if [ -z "$application_identity" ] && is_signable "$v_source" && lacks_certificate "$v_source"; then
                fail_hint="It has no signature, or only an ad-hoc one: pass --application-identity and this script signs the copy it packages."
            fi
            check_artifact_signature "$v_source" "$v_label" "$v_signed_by" "$v_hardened" "$v_timestamp"
            printf '  %s: signature ok\n' "$v_label"
            fail_hint=""
        fi
    fi

    if [ -n "$v_version_flag" ]; then
        v_info="$(info_plist_of "$v_source")" || v_info=""
        if [ -n "$v_info" ]; then
            # A bundle answers from its Info.plist rather than by being run.
            v_reported="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -expect string "$v_info" 2>/dev/null)" || v_reported=""
        else
            v_line="$("$v_source" "$v_version_flag" </dev/null 2>/dev/null | /usr/bin/head -n 1)" || v_line=""
            v_reported="$(printf '%s' "$v_line" | /usr/bin/grep -oE '[0-9]+(\.[0-9]+)+([0-9A-Za-z.+_-]*)?' 2>/dev/null | /usr/bin/head -n 1)" || v_reported=""
        fi
        [ -n "$v_reported" ] || fail "$v_label: reports no version to compare against $component_version"
        if [ "$v_reported" != "$component_version" ]; then
            fail "$v_label: reports version $v_reported, but this is being built as $component_version. The artifacts folder may be stale."
        fi
        printf '  %s: reports version %s\n' "$v_label" "$v_reported"
    fi
    return 0
}

# pb_normalize_path <path>
#
# Collapse runs of slashes, drop "." components, and drop any trailing slash.
# Deliberately does NOT resolve "..", which is refused outright instead:
# resolving it lexically is wrong wherever a symlink is involved.
#
# The trailing slash is not cosmetic. Without this, "dirname" on a destination
# ending in "/" returns the symlink's PARENT rather than the symlink, so the
# containment test below inspects the wrong node and passes; and "[ -L x/ ]" is
# FALSE, because a trailing slash makes the kernel resolve the link - while
# "ditto" still writes straight through it.
pb_normalize_path() {
    n_path="$1"; n_leading=""; n_rest="$n_path"; n_result=""
    case "$n_path" in
        /*) n_leading="/" ;;
    esac
    while [ -n "$n_rest" ]; do
        n_part="${n_rest%%/*}"
        case "$n_rest" in
            */*) n_rest="${n_rest#*/}" ;;
            *) n_rest="" ;;
        esac
        case "$n_part" in
            ''|.) continue ;;
        esac
        n_result="$n_result/$n_part"
    done
    if [ -z "$n_result" ]; then
        printf '%s' "${n_leading:-.}"
    elif [ -n "$n_leading" ]; then
        printf '%s' "$n_result"
    else
        printf '%s' "${n_result#/}"
    fi
}

# pb_assert_inside <path-that-must-exist> <root> <destination-for-the-message>
pb_assert_inside() {
    a_real="$(cd -P "$1" 2>/dev/null && /bin/pwd -P)"
    a_root="$(cd -P "$2" 2>/dev/null && /bin/pwd -P)"
    if [ -z "$a_real" ] || [ -z "$a_root" ]; then
        fail "Could not resolve the staging path for $3"
    fi
    case "$a_real" in
        "$a_root"|"$a_root"/*) ;;
        *) fail "Destination $3 resolves outside the payload root" ;;
    esac
}

# stage_entry <source> <destination> <mode> <signed_by> <hardened> <timestamp>
#
# This carries its own copy of the app's payload-root containment guard rather
# than calling into a library, because it runs on a build machine where no
# library exists. It must stay in step with stage_payload_root in
# lib.packagebuilder.build.sh: a document the app refuses to build must not be
# buildable by the script the app exported from it.
stage_entry() {
    s_source="$1"; s_destination="$2"; s_mode="$3"
    s_signed_by="${4-}"; s_hardened="${5-}"; s_timestamp="${6-}"
    # Refused outright rather than resolved: resolving ".." lexically is wrong
    # wherever a symlink is involved.
    case "/$s_destination/" in
        */../*) fail "Destination $s_destination must not contain \"..\"" ;;
    esac
    # A newline would be recorded as its first line only in the line-oriented
    # record file below, so the nesting check would compare a truncated string
    # and let a nesting document through - which is exactly the invariant this
    # helper's header promises. Refused rather than escaped: a newline in an
    # install path is not something to guess the intent of.
    if [ "$s_destination" != "$(printf '%s' "$s_destination" | /usr/bin/tr -d '\n')" ]; then
        fail "Destination contains a line break, which cannot be installed"
    fi
    s_destination="$(pb_normalize_path "$s_destination")"
    case "$s_destination" in
        "$install_location"|"${install_location%/}/"*) ;;
        *) fail "Destination $s_destination is not under the install location $install_location" ;;
    esac
    s_relative="${s_destination#"${install_location%/}"}"
    s_relative="${s_relative#/}"
    [ -n "$s_relative" ] || fail "Destination $s_destination stages to nothing"

    # Two destinations may not nest, and neither may repeat - the same
    # precondition the app applies before it stages anything. This was the last
    # guard the app had and this copy did not, which made the comment above
    # false: the app refused a nesting document and then handed you a script
    # that built it. Compared against the destinations already staged in THIS
    # run, read from a file so the loop does not run in a subshell.
    if [ -f "$staged_destinations" ]; then
        while IFS= read -r s_prev; do
            [ -n "$s_prev" ] || continue
            if [ "$s_prev" = "$s_destination" ]; then
                fail "Destination $s_destination is installed to twice"
            fi
            case "$s_destination/" in
                "$s_prev"/*) fail "Destination $s_destination installs inside $s_prev" ;;
            esac
            case "$s_prev/" in
                "$s_destination"/*) fail "Destination $s_prev installs inside $s_destination" ;;
            esac
        done < "$staged_destinations"
    fi
    printf '%s\n' "$s_destination" >> "$staged_destinations"

    s_target="$payload_root/$s_relative"
    s_parent="$(/usr/bin/dirname "$s_target")"

    # BEFORE mkdir, not after. "mkdir -p" follows symlink components, so by the
    # time the parent exists the escape has already happened - the refusal would
    # be accurate and too late, with directories already created outside. Climb
    # to the deepest ancestor that exists and check that one; if it resolves
    # outside, everything mkdir would create beneath it does too.
    s_ancestor="$s_parent"
    while [ ! -d "$s_ancestor" ]; do
        s_next="$(/usr/bin/dirname "$s_ancestor")"
        [ "$s_next" != "$s_ancestor" ] || break
        s_ancestor="$s_next"
    done
    pb_assert_inside "$s_ancestor" "$payload_root" "$s_destination"

    /bin/mkdir -p "$s_parent" || fail "Could not create the staging path for $s_relative"
    # And again once it exists, as the backstop. This is the check that sees what
    # the file system sees, and the reason the string comparisons above are not
    # enough on their own: APFS folds case and folds NFD to NFC, so two
    # destinations that compare unequal as strings can name one directory.
    pb_assert_inside "$s_parent" "$payload_root" "$s_destination"

    # And the leaf, which the parent check cannot cover: "ditto" of a directory
    # onto an existing symlink writes through it, and "chmod" without -h follows
    # it. The payload root is this script's own, so a symlink already sitting
    # here was put there by an earlier entry.
    if [ -L "$s_target" ]; then
        fail "Destination $s_destination is a symlink staged by an earlier item"
    fi
    /usr/bin/ditto "$s_source" "$s_target" || fail "Could not copy $s_source"
    # Signed before the mode is applied: signing rewrites the file, and a mode
    # such as 0555 would forbid it. Decided on the source, with the test
    # verify_entry used to leave the signature checks to this step: the staged
    # copy can carry another name, is_signable reads the name, and the copy
    # would ship unsigned and unchecked.
    if [ -n "$application_identity" ] &&
       { [ -n "$s_signed_by" ] || [ "$s_hardened" = "1" ] || [ "$s_timestamp" = "1" ]; } &&
       is_signable "$s_source" && lacks_certificate "$s_source"; then
        sign_staged "$s_target" "$s_relative"
        check_artifact_signature "$s_target" "$s_relative" "$s_signed_by" "$s_hardened" "$s_timestamp"
        printf '  signed %s with %s\n' "$s_relative" "$application_identity"
    fi
    /bin/chmod "$s_mode" "$s_target" || fail "Could not set mode $s_mode on $s_relative"
    printf '  staged %s\n' "$s_relative"
}
PB_HELPERS
        printf '\n'

        # --- The signer a bundle needs, only when it can be asked for ---------
        # A bare executable is signed with one codesign call, but a bundle's nested
        # code has to be signed inside out, which is what the app's bundled
        # codesign_applet.sh does. The script has to run where PackageBuilder is
        # not installed, so the signer is written into it whole, and only for a
        # document that signs artifacts: the rest would carry a thousand lines
        # nothing runs. The heredoc delimiter is checked against the signer's
        # own lines, since one of them matching would end the text early.
        if [ -n "$application_identity" ]; then
            if [ ! -f "$codesign_applet" ]; then
                printf 'export: the bundled signer is missing: %s\n' "$codesign_applet" >&2
                return 1
            fi
            delimiter_lines="$(/usr/bin/grep -cx 'PB_CODESIGN_APPLET' "$codesign_applet")"
            if [ "$delimiter_lines" != "0" ]; then
                printf 'export: the bundled signer contains the line that would end its heredoc\n' >&2
                return 1
            fi
            printf '%s\n' '# --- The signer for bundles, from PackageBuilder'\''s bundled codesign_applet.sh ---'
            printf '%s\n' '/bin/cat > "$staging_dir/codesign_applet.sh" <<'\''PB_CODESIGN_APPLET'\'' || fail "Could not write the signer for bundles"'
            /bin/cat "$codesign_applet" || return 1
            printf '%s\n' 'PB_CODESIGN_APPLET'
            printf '\n'
        fi

        # --- What the app refuses about the domain -----------------------------
        # The same two refusals check_distribution_preconditions makes, written
        # into the script because this generator runs no preconditions. Without
        # them a misspelled domain exported a system package, and a Root
        # component under "user" was quietly given auth="none".
        local stated_domain="$(model_get /DISTRIBUTION/DOMAIN)"
        case "$stated_domain" in
            ''|system|user) ;;
            *) printf 'fail %s\n' "$(sh_quote "Installs for (DISTRIBUTION/DOMAIN) is \"$stated_domain\" - it must be system or user")" ;;
        esac
        if [ "$stated_domain" = "user" ]; then
            component_index=0
            while [ "$component_index" -lt "$total_components" ]; do
                if [ "$(component_get AUTH "$component_index")" = "Root" ]; then
                    printf 'fail %s\n' "$(sh_quote "Component $((component_index + 1)): Authentication is Root, but a package that installs for the user cannot ask for an administrator password - set it to User")"
                fi
                component_index=$((component_index + 1))
            done
        fi

        # --- One block per component ------------------------------------------
        # Unrolled here at generation time, the same way the payload entries
        # are. The emitted script has no loop of its own, so what it does to
        # each component is readable in the order it happens - and a reader
        # comparing it against the app's own build sees the same steps.
        component_index=0
        while [ "$component_index" -lt "$total_components" ]; do
        identifier="$(component_get IDENTIFIER "$component_index")"
        # As the document writes it, domain root standing in for empty. It is
        # emitted in the form pkgbuild takes - "~/x" becomes "/x" for a package
        # that installs for the user - with its tokens left for the script to
        # expand, so --version moves a versioned install location too.
        install_location="$(component_get INSTALL_LOCATION "$component_index")"
        [ -n "$install_location" ] || install_location="$(domain_root)"
        overwrite="$(bool_str "$(component_get_bool OVERWRITE_PERMISSIONS "$component_index")")"
        relocatable="$(component_get_bool RELOCATABLE "$component_index")"
        # The stored values, not the resolved ones: these go through
        # emit_runtime_path like every other path, so a script kept beside the
        # artifacts follows --artifacts-dir instead of being frozen to this
        # machine. Resolving them here also lost them entirely when the
        # artifacts folder was unset - resolve_stored_path returns empty, and
        # the whole scripts block silently disappeared from the exported build.
        # Found in review, 2026-08-07.
        preinstall="$(component_get PREINSTALL "$component_index")"
        postinstall="$(component_get POSTINSTALL "$component_index")"
        add_to_path="$(component_get ADD_TO_PATH "$component_index")"
        entry_count="$(payload_count "$component_index")"
        component_basename="$(component_package_basename "$component_index")"
        # Component 0 keeps the unsuffixed staging root, so a single-component
        # export produces the script it always produced.
        if [ "$component_index" = "0" ]; then
            component_root="root"
            component_scripts="scripts"
        else
            component_root="root-$component_index"
            component_scripts="scripts-$component_index"
        fi

        if [ "$total_components" -gt 1 ]; then
            printf '# --- Component %s of %s: %s ---\n' \
                "$((component_index + 1))" "$total_components" "$(comment_safe "$identifier")"
        fi
        printf 'identifier=%s\n' "$(sh_quote "$identifier")"
        # A component that states its own version gets it as a literal; one that
        # does not follows "$package_version", so --version on the command line
        # still moves every component that never asked to differ. Writing the
        # resolved value for both would have silently broken that option.
        component_own_version="$(component_get VERSION "$component_index")"
        if [ -n "$component_own_version" ]; then
            printf 'component_version=%s\n' "$(sh_quote "$component_own_version")"
            # The same two checks the script already runs on package_version,
            # for the same reason: this value is spliced raw into the pkg-ref,
            # and without them a version carrying an angle bracket produces a
            # Distribution that productbuild rejects with an XML parse error
            # after both components have already been built. The charset that
            # passes cannot contain an XML metacharacter, which is why nothing
            # downstream has to escape it.
            printf '%s\n' 'case "$component_version" in'
            printf '%s\n' "    ''|[!0-9]*) fail \"Component version '\$component_version' must start with a digit\" ;;"
            printf '%s\n' 'esac'
            printf '%s\n' 'case "$component_version" in'
            printf '%s\n' "    *[!0-9A-Za-z.+_-]*) fail \"Component version '\$component_version' may hold only letters, digits, . + _ or -\" ;;"
            printf '%s\n' 'esac'
        else
            printf 'component_version="$package_version"\n'
        fi
        # A location that does not fit the domain is refused in the script, the
        # way the app refuses it, rather than exported as a build of the wrong
        # thing: this generator runs no preconditions of its own.
        domain_problem="$(domain_path_problem "$(expand_tokens "$install_location")" "Install location")"
        if [ -n "$domain_problem" ]; then
            printf 'fail %s\n' "$(sh_quote "$domain_problem")"
        fi
        printf 'install_location=%s\n' "$(emit_runtime_text "$(target_path "$install_location")")"
        # pkgbuild would take a ".." in the location wherever it led - out of
        # the home folder, for a per-user package. A literal one is judged here,
        # since the app's own refusal needs a build this export does not run;
        # one carrying a token is text this script has not seen until it runs.
        case "$install_location" in
            *'${'*)
                printf '%s\n' 'case "/$install_location/" in */../*) fail "Install location $install_location must not contain \"..\"" ;; esac'
                ;;
            *)
                if path_has_dotdot "$install_location"; then
                    printf 'fail %s\n' "$(sh_quote "Install location \"$install_location\" must not contain \"..\"")"
                fi
                ;;
        esac
        printf 'overwrite_permissions=%s\n' "$(sh_quote "$overwrite")"
        printf 'payload_root="$staging_dir"/%s\n' "$(sh_quote "$component_root")"
        printf '/bin/mkdir -p "$payload_root" || fail "Could not create the staging directory"\n'
        printf '\n'

        # --- The payload, one call per entry ----------------------------------
        printf 'announce "VERIFY the payload against what the document asserts"\n'
        index=0
        while [ "$index" -lt "$entry_count" ]; do
            printf 'verify_entry %s %s %s %s %s %s\n' \
                "$(emit_runtime_path "$(payload_get "$index" SOURCE "$component_index")")" \
                "$(sh_quote "$(payload_archs_get "$index" "$component_index" | /usr/bin/tr '\n' ' ')")" \
                "$(sh_quote "$(payload_get "$index" VERIFY/SIGNED_BY "$component_index")")" \
                "$(sh_quote "$(payload_bool_get "$index" VERIFY/HARDENED_RUNTIME "$component_index")")" \
                "$(sh_quote "$(payload_bool_get "$index" VERIFY/SECURE_TIMESTAMP "$component_index")")" \
                "$(sh_quote "$(payload_get "$index" VERIFY/VERSION_FLAG "$component_index")")"
            index=$((index + 1))
        done
        printf '\n'
        printf 'announce "STAGE the payload"\n'
        index=0
        while [ "$index" -lt "$entry_count" ]; do
            # The destination goes through emit_runtime_text, not
            # emit_runtime_path: it names a place on the *installed* volume,
            # not a file on the machine running the build, so resolving it
            # against the document's folder would be meaningless.
            #
            # Written in the form pkgbuild takes, so the script's own checks
            # compare it with the install location as they always have. One
            # that does not fit the domain becomes a refusal instead.
            stored="$(payload_get "$index" DESTINATION "$component_index")"
            domain_problem="$(domain_path_problem "$(expand_tokens "$stored")" "Destination")"
            if [ -n "$domain_problem" ]; then
                printf 'fail %s\n' "$(sh_quote "Item $((index + 1)): $domain_problem")"
            fi
            # The three signature assertions again, because an item signed as
            # it is staged is checked against them once it has been.
            printf 'stage_entry %s %s %s %s %s %s\n' \
                "$(emit_runtime_path "$(payload_get "$index" SOURCE "$component_index")")" \
                "$(emit_runtime_text "$(target_path "$stored")")" \
                "$(sh_quote "$(payload_get "$index" MODE "$component_index")")" \
                "$(sh_quote "$(payload_get "$index" VERIFY/SIGNED_BY "$component_index")")" \
                "$(sh_quote "$(payload_bool_get "$index" VERIFY/HARDENED_RUNTIME "$component_index")")" \
                "$(sh_quote "$(payload_bool_get "$index" VERIFY/SECURE_TIMESTAMP "$component_index")")"
            index=$((index + 1))
        done
        printf '\n'

        # --- Component scripts, only when the document has any ----------------
        if [ -n "$preinstall" ] || [ -n "$postinstall" ] || [ -n "$add_to_path" ]; then
            # One folder per component, cleared first. A single shared folder
            # carried one component's scripts into the next component's
            # package: a preinstall-only component after one with a
            # postinstall shipped that postinstall too.
            printf 'scripts_dir="$staging_dir"/%s\n' "$(sh_quote "$component_scripts")"
            printf '/bin/rm -rf "$scripts_dir"\n'
            printf '/bin/mkdir -p "$scripts_dir" || fail "Could not create the scripts directory"\n'
            # Add to PATH: the app's own postinstall and the script it runs,
            # written into the script whole, since the machine running it has
            # no PackageBuilder to copy them from. A value the app would refuse
            # becomes a refusal here too, and nothing of it is written: its
            # characters are what the refusal is about.
            if [ -n "$add_to_path" ]; then
                domain_problem="$(add_to_path_problem "$component_index")"
                if [ -n "$domain_problem" ]; then
                    printf 'fail %s\n' "$(sh_quote "Component $((component_index + 1)): $domain_problem")"
                else
                    printf "/bin/cat > \"\$scripts_dir/%s\" <<'PB_ADD_TO_PATH_SCRIPT' || fail \"Could not write %s\"\n" \
                        "$PB_ADD_TO_PATH_NAME" "$PB_ADD_TO_PATH_NAME"
                    /bin/cat "$PB_ADD_TO_PATH_SCRIPT" || return 1
                    printf 'PB_ADD_TO_PATH_SCRIPT\n'
                    printf '/bin/chmod 755 "$scripts_dir/%s"\n' "$PB_ADD_TO_PATH_NAME"
                    printf "/bin/cat > \"\$scripts_dir/postinstall\" <<'PB_ADD_TO_PATH_POSTINSTALL' || fail \"Could not write the postinstall script\"\n"
                    add_to_path_postinstall "$(add_to_path_folder "$add_to_path")" "$name"
                    printf 'PB_ADD_TO_PATH_POSTINSTALL\n'
                    printf '/bin/chmod 755 "$scripts_dir/postinstall"\n'
                fi
            fi
            # emit_runtime_path, not sh_quote: these are paths and may carry the
            # same ${ARTIFACTS_DIR} and ${PROJECT_DIR} tokens every other path in
            # the document may carry. sh_quote froze the token as literal text, so
            # a document with a token-bearing component script exported a script
            # that demanded --artifacts-dir and then ignored it, failing on the
            # copy. Found in review, 2026-08-07.
            if [ -n "$preinstall" ]; then
                printf '/bin/cp %s "$scripts_dir/preinstall" || fail "preinstall script is not there"\n' "$(emit_runtime_path "$preinstall")"
                printf '/bin/chmod 755 "$scripts_dir/preinstall"\n'
            fi
            if [ -n "$postinstall" ]; then
                printf '/bin/cp %s "$scripts_dir/postinstall" || fail "postinstall script is not there"\n' "$(emit_runtime_path "$postinstall")"
                printf '/bin/chmod 755 "$scripts_dir/postinstall"\n'
            fi
            printf '\n'
        fi

        # --- pkgbuild and the PackageInfo patch -------------------------------
        printf 'announce "PKGBUILD component package"\n'
        printf 'component_package="$component_dir"/%s\n' "$(sh_quote "$component_basename.pkg")"
        if [ "$entry_count" = "0" ]; then
            # A component that only runs scripts, as the app builds it: no Bom,
            # no Payload, nothing to relocate. The install location still goes
            # in, because Installer hands it to the scripts as $2.
            if [ -n "$preinstall" ] || [ -n "$postinstall" ] || [ -n "$add_to_path" ]; then
                /bin/cat <<'PB_PKGBUILD_NOPAYLOAD'
/usr/bin/pkgbuild --nopayload --identifier "$identifier" --version "$component_version" \
    --install-location "$install_location" --ownership recommended \
    --scripts "$scripts_dir" "$component_package" \
    || fail "pkgbuild failed"
PB_PKGBUILD_NOPAYLOAD
            else
                printf 'fail %s\n' "$(sh_quote "Component $((component_index + 1)): the payload is empty and there are no install scripts - there is nothing to install")"
            fi
        else
            if [ "$relocatable" = "1" ]; then
                printf '# The document asks for relocatable bundles.\nbundle_relocatable=YES\n'
            else
                printf 'bundle_relocatable=NO\n'
            fi
            /bin/cat <<'PB_RELOCATE'
# Bundles are not relocatable unless the document asks: a
# relocatable bundle makes Installer follow Spotlight to any existing copy of
# the bundle identifier - a stale copy in ~/Downloads silently becomes the
# install target. pkgbuild --analyze writes a component plist, and every
# entry's BundleIsRelocatable is set to $bundle_relocatable, never left to
# pkgbuild: up to macOS 26 it made bundles relocatable, on macOS 27 it makes
# none. No entries means no bundles, and the plist is not passed at all.
component_plist="$staging_dir/component.plist"
/usr/bin/pkgbuild --analyze --root "$payload_root" "$component_plist" >/dev/null 2>&1 \
    || fail "pkgbuild --analyze failed"
# Treating an unreadable plist as "no bundles" would drop --component-plist and
# ship pkgbuild's default for relocation, whatever this macOS makes it - the
# exact hazard this block exists to prevent, with nothing printed. And
# "readable" is not enough: plutil reads a file of garbage as an old-style plist holding one bare string. So the
# file is converted to XML, and the root must be an array, which is what
# --analyze always writes - "<array/>" when there are no bundles. Only then is a
# missing entry 0 taken to mean there are no bundles. The root element is the
# only one at column 0; everything inside it is indented.
component_xml="$staging_dir/component.xml"
/usr/bin/plutil -convert xml1 -o "$component_xml" "$component_plist" >/dev/null 2>&1
converted=$?
if [ "$converted" -ne 0 ]; then
    fail "Could not read the component plist that pkgbuild --analyze wrote: $component_plist"
fi
/usr/bin/grep -q '^<array' "$component_xml"
is_array=$?
if [ "$is_array" -ne 0 ]; then
    fail "The component plist that pkgbuild --analyze wrote is not an array: $component_plist"
fi

reloc_index=0
while true; do
    /usr/bin/plutil -extract "$reloc_index" xml1 -o /dev/null "$component_plist" >/dev/null 2>&1
    entry_present=$?
    if [ "$entry_present" -ne 0 ]; then
        break
    fi
    # "-replace" creates the key when --analyze left it out, which it does for
    # a bundle it does not consider relocatable, and on macOS 27 for every one.
    /usr/bin/plutil -replace "$reloc_index.BundleIsRelocatable" -bool "$bundle_relocatable" "$component_plist" \
        || fail "Could not set relocation for bundle $reloc_index"
    reloc_index=$((reloc_index + 1))
done
if [ "$reloc_index" -eq 0 ]; then
    component_plist=""
fi
PB_RELOCATE
        fi
        # The scripts flag is frozen by whether the document has scripts; the
        # component plist branches at run time on whether --analyze found
        # bundles. No arrays in POSIX sh, so the branches are spelled out.
        # A component with no payload was built above, with --nopayload.
        if [ "$entry_count" = "0" ]; then
            :
        elif [ -n "$preinstall" ] || [ -n "$postinstall" ] || [ -n "$add_to_path" ]; then
            /bin/cat <<'PB_PKGBUILD_SCRIPTS'
if [ -n "$component_plist" ]; then
    /usr/bin/pkgbuild --root "$payload_root" --identifier "$identifier" --version "$component_version" \
        --install-location "$install_location" --ownership recommended \
        --scripts "$scripts_dir" --component-plist "$component_plist" "$component_package" \
        || fail "pkgbuild failed"
else
    /usr/bin/pkgbuild --root "$payload_root" --identifier "$identifier" --version "$component_version" \
        --install-location "$install_location" --ownership recommended \
        --scripts "$scripts_dir" "$component_package" \
        || fail "pkgbuild failed"
fi
PB_PKGBUILD_SCRIPTS
        else
            /bin/cat <<'PB_PKGBUILD_PLAIN'
if [ -n "$component_plist" ]; then
    /usr/bin/pkgbuild --root "$payload_root" --identifier "$identifier" --version "$component_version" \
        --install-location "$install_location" --ownership recommended \
        --component-plist "$component_plist" "$component_package" \
        || fail "pkgbuild failed"
else
    /usr/bin/pkgbuild --root "$payload_root" --identifier "$identifier" --version "$component_version" \
        --install-location "$install_location" --ownership recommended "$component_package" \
        || fail "pkgbuild failed"
fi
PB_PKGBUILD_PLAIN
        fi
        printf '\n'
        /bin/cat <<'PB_PATCH'
# pkgbuild always writes overwrite-permissions="true", which tells Installer to
# apply the BOM's root:wheel owner and mode to directories that already exist -
# with a payload under /usr/local that resets a Homebrew user's /usr/local.
# pkgbuild has no option for it, so PackageInfo is patched through an
# expand/flatten round trip; --expand keeps Payload and Bom opaque. The grep is
# not decoration: a silently failed sed would ship the harmful package.
expand_dir="$staging_dir/expand"
# Removed first. pkgutil --expand refuses a directory that already exists, and
# with several components this block runs once per component into the same
# scratch path - so the second one failed outright until this line was here.
/bin/rm -rf "$expand_dir"
/usr/sbin/pkgutil --expand "$component_package" "$expand_dir" || fail "pkgutil --expand failed"
[ -f "$expand_dir/PackageInfo" ] || fail "The component package has no PackageInfo"
/usr/bin/sed -i '' "s/overwrite-permissions=\"[a-z]*\"/overwrite-permissions=\"$overwrite_permissions\"/" "$expand_dir/PackageInfo"
/usr/bin/grep -q "overwrite-permissions=\"$overwrite_permissions\"" "$expand_dir/PackageInfo" \
    || fail "Could not set overwrite-permissions to $overwrite_permissions"
/bin/rm -f "$component_package"
/usr/sbin/pkgutil --flatten "$expand_dir" "$component_package" || fail "pkgutil --flatten failed"
printf 'overwrite-permissions set to %s\n' "$overwrite_permissions"
PB_PATCH
        printf '\n'

        component_index=$((component_index + 1))
        done

        # --- Distribution.xml --------------------------------------------------
        # Emitted as quoted printf lines rather than a heredoc. A heredoc is
        # terminated by a line equal to its terminator, and no terminator can
        # be chosen that a document value provably cannot contain - a title of
        # "X\nPB_DIST_XML\n<command>" would end the document early and put the
        # rest at top level. Quoted printf arguments have no such escape: the
        # value is XML-escaped for the file's sake and sh_quoted for the
        # script's, and a newline inside it stays inside the quotes. Found in
        # review, 2026-08-07.
        #
        # The version is the one runtime splice, kept outside the quoting as a
        # %s argument; its character set is constrained above to be XML-safe.
        printf 'announce "PRODUCTBUILD distribution package"\n'
        printf 'dist_xml="$staging_dir/Distribution.xml"\n'
        printf ': > "$dist_xml" || fail "Could not write the Distribution XML"\n'
        emit_xml_line '<?xml version="1.0" encoding="UTF-8"?>'
        emit_xml_line '<installer-gui-script minSpecVersion="2">'
        local options_line='    <options'
        if [ -n "$architectures" ]; then
            options_line="$options_line hostArchitectures=\"$(xml_escape "$architectures")\""
        fi
        emit_xml_line "$options_line customize=\"$(xml_escape "$customize")\" require-scripts=\"$require_scripts\"/>"
        # The same line the app writes, from the same constant, and only when
        # the package installs for the user.
        if [ "$(install_domain)" = "user" ]; then
            emit_xml_line "$DISTRIBUTION_USER_DOMAINS"
        fi
        if [ -n "$min_os" ]; then
            emit_xml_line '    <volume-check>'
            emit_xml_line '        <allowed-os-versions>'
            emit_xml_line "            <os-version min=\"$(xml_escape "$min_os")\"/>"
            emit_xml_line '        </allowed-os-versions>'
            emit_xml_line '    </volume-check>'
        fi
        emit_xml_line "    <title>$(xml_escape "$title")</title>"
        local element base
        for pair in $DISTRIBUTION_RESOURCE_KINDS; do
            model_key="${pair%%:*}"
            element="${pair#*:}"
            stored="$(model_get "/DISTRIBUTION/RESOURCES/$model_key")"
            [ -n "$stored" ] || continue
            base="$(/usr/bin/basename "$stored")"
            # Same refusal as the staging site. Harmless today only because the
            # XML is generated before the resources are staged, so the staging
            # guard fires first - which is an ordering accident, not a defense.
            case "$base" in
                ''|.|..|*/*) continue ;;
            esac
            emit_xml_line "    <$element file=\"$(xml_escape "$base")\"/>"
        done
        # One line, one choice and one terminal pkg-ref per component, in the
        # same order the app's own generator writes them - the exported script
        # is compared against it byte for byte by the test suite.
        emit_xml_line '    <choices-outline>'
        component_index=0
        while [ "$component_index" -lt "$total_components" ]; do
            choice_id="$(distribution_choice_id "$(component_get IDENTIFIER "$component_index")")"
            emit_xml_line "        <line choice=\"$(xml_escape "$choice_id")\"/>"
            component_index=$((component_index + 1))
        done
        emit_xml_line '    </choices-outline>'

        component_index=0
        while [ "$component_index" -lt "$total_components" ]; do
            identifier="$(component_get IDENTIFIER "$component_index")"
            choice_id="$(distribution_choice_id "$identifier")"
            local choice_open="    <choice id=\"$(xml_escape "$choice_id")\" title=\"$(xml_escape "$(component_title "$component_index")")\" description=\"$(xml_escape "$(component_get DESCRIPTION "$component_index")")\""
            # Written only when it is false, for the same reason the app writes
            # it only then: productbuild starts a choice selected, so emitting
            # the default would change the bytes of every package that has never
            # asked for anything else.
            if [ "$(component_get_bool SELECTED "$component_index")" = "0" ]; then
                choice_open="$choice_open start_selected=\"false\""
            fi
            emit_xml_line "$choice_open>"
            emit_xml_line "        <pkg-ref id=\"$(xml_escape "$identifier")\"/>"
            emit_xml_line '    </choice>'
            component_index=$((component_index + 1))
        done

        # The one line carrying a runtime value. Three %s and three arguments,
        # so neither the quoted text around the version nor the version itself
        # is ever read as a format.
        component_index=0
        while [ "$component_index" -lt "$total_components" ]; do
            identifier="$(component_get IDENTIFIER "$component_index")"
            auth="$(component_pkgref_auth "$component_index")"
            # Not "$component_version": the per-component regions all assign
            # that one variable, so by the time the Distribution is written it
            # holds the LAST component's value. What is chosen here is the
            # EXPRESSION, not the value - a literal for a component that states
            # its own version, and "$package_version" for one that inherits, so
            # --version on the command line still moves the pkg-ref of every
            # component that never asked to differ. Freezing the value instead
            # would let --version change what pkgbuild stamps while the pkg-ref
            # went on claiming the old number.
            component_own_version="$(component_get VERSION "$component_index")"
            if [ -n "$component_own_version" ]; then
                version_expression="$(sh_quote "$component_own_version")"
            else
                version_expression='"$package_version"'
            fi
            printf 'printf %s %s %s %s >> "$dist_xml"\n' \
                "'%s%s%s'" \
                "$(sh_quote "    <pkg-ref id=\"$(xml_escape "$identifier")\" version=\"")" \
                "$version_expression" \
                "$(sh_quote "\" auth=\"$(xml_escape "$auth")\">#$(xml_escape "$(component_package_basename "$component_index")").pkg</pkg-ref>
")"
            component_index=$((component_index + 1))
        done
        emit_xml_line '</installer-gui-script>'
        printf '\n'

        # --- Presentation resources, one ditto per declared file --------------
        local have_resources=0
        for pair in $DISTRIBUTION_RESOURCE_KINDS; do
            model_key="${pair%%:*}"
            [ -n "$(model_get "/DISTRIBUTION/RESOURCES/$model_key")" ] || continue
            if [ "$have_resources" = "0" ]; then
                printf 'resources_dir="$staging_dir/Resources"\n'
                printf '/bin/mkdir -p "$resources_dir" || fail "Could not create the resources directory"\n'
                have_resources=1
            fi
            stored="$(model_get "/DISTRIBUTION/RESOURCES/$model_key")"
            base="$(/usr/bin/basename "$stored")"
            # Same refusal the build applies, and for the same reason: basename
            # of a path ending in "/.." is "..", which aims the copy at the
            # staging directory itself and clobbers Distribution.xml and the
            # component root mid-run. A resource is staged under its own file
            # name, and "." and ".." are not file names. The "*/*" arm catches
            # "/", whose basename is "/" rather than the empty string - that one
            # emits "ditto / ..." and copies the whole boot volume.
            case "$base" in
                ''|.|..|*/*)
                    printf 'export: %s resource %s does not name a file\n' "$model_key" "$stored" >&2
                    return 1
                    ;;
            esac
            printf '/usr/bin/ditto %s "$resources_dir/"%s || fail "%s resource is not there"\n' \
                "$(emit_runtime_path "$stored")" "$(sh_quote "$base")" "$model_key"
        done
        printf '\n'
        printf 'unsigned_package="$staging_dir/$project_name-unsigned.pkg"\n'
        if [ "$have_resources" = "1" ]; then
            /bin/cat <<'PB_PRODUCTBUILD_RES'
/usr/bin/productbuild --distribution "$staging_dir/Distribution.xml" \
    --resources "$resources_dir" --package-path "$component_dir" "$unsigned_package" \
    || fail "productbuild failed"
PB_PRODUCTBUILD_RES
        else
            /bin/cat <<'PB_PRODUCTBUILD'
/usr/bin/productbuild --distribution "$staging_dir/Distribution.xml" \
    --package-path "$component_dir" "$unsigned_package" \
    || fail "productbuild failed"
PB_PRODUCTBUILD
        fi
        printf '\n'

        # --- Sign and land -----------------------------------------------------
        printf 'package_name=%s\n' "$(emit_runtime_text "$name_pattern")"
        /bin/cat <<'PB_SIGN'
# A path separator here would put every write below outside --output-dir
# entirely: "../elsewhere.pkg" lands one directory above it and reports
# success. The app refuses the same value in its signing preconditions, and
# the exported script has to refuse it too, since --version reaches this name.
case "$package_name" in
    ''|*/*) fail "The package file name '$package_name' must not be empty or contain a path separator" ;;
esac
case "$package_name" in
    *.pkg|*.PKG|*.Pkg) unsigned_name="${package_name%.*}-unsigned.pkg" ;;
    *) unsigned_name="$package_name-unsigned.pkg"; package_name="$package_name.pkg" ;;
esac
/bin/mkdir -p "$output_dir" || fail "Could not create the output folder $output_dir"

if [ "$do_codesign" = "1" ]; then
    announce "PRODUCTSIGN installer package"
    # Signed in the staging directory and verified there, then landed through a
    # sibling temp file and a rename, so the output folder never holds an
    # unsigned or half-written package under a real name.
    staged_signed="$staging_dir/signed.pkg"
    /usr/bin/productsign --sign "$installer_identity" "$unsigned_package" "$staged_signed" \
        || fail "productsign failed; the output folder was not touched"
    /usr/sbin/pkgutil --check-signature "$staged_signed" \
        || fail "The signed package did not verify; the output folder was not touched"
    landing="$output_dir/.$package_name.$$.makepkg"
    /bin/cp "$staged_signed" "$landing" || fail "Could not write into $output_dir"
    /bin/mv -f "$landing" "$output_dir/$package_name" \
        || { /bin/rm -f "$landing"; fail "Could not put the signed package in place"; }
    final_package="$output_dir/$package_name"
else
    announce "UNSIGNED build - skipping productsign"
    # Landed the same way the signed package is, for the same reason: a copy
    # written straight onto the final name leaves a truncated .pkg under that
    # name if it is interrupted, and a truncated package looks like a finished
    # one until something tries to expand it.
    landing="$output_dir/.$unsigned_name.$$.makepkg"
    /bin/cp "$unsigned_package" "$landing" || fail "Could not write into $output_dir"
    /bin/mv -f "$landing" "$output_dir/$unsigned_name" \
        || { /bin/rm -f "$landing"; fail "Could not put the package in place"; }
    final_package="$output_dir/$unsigned_name"
fi

announce "DONE"
printf 'Package:    %s\n' "$final_package"
printf 'Version:    %s\n' "$package_version"
PB_SIGN
        # Frozen at export time rather than read back from "$identifier", which
        # by now holds whatever the LAST component set it to: the summary would
        # name one component and present it as the package's. The version above
        # stays a runtime value because --version can change it; an identifier
        # cannot.
        if [ "$total_components" -le 1 ]; then
            printf 'printf %s %s\n' "'Identifier: %s\n'" \
                "$(sh_quote "$(component_get IDENTIFIER 0)")"
        else
            printf 'printf %s %s\n' "'Components: %s\n'" "$(sh_quote "$total_components")"
            component_index=0
            while [ "$component_index" -lt "$total_components" ]; do
                printf 'printf %s %s\n' "'  %s\n'" \
                    "$(sh_quote "$(component_get IDENTIFIER "$component_index")")"
                component_index=$((component_index + 1))
            done
        fi
        /bin/cat <<'PB_SIGN'
printf '\n'
if [ "$do_codesign" = "1" ]; then
    printf 'This package is signed but NOT notarized. Notarize and staple it with:\n'
    printf '  xcrun notarytool submit "%s" --keychain-profile <profile> --wait\n' "$final_package"
    printf '  xcrun stapler staple "%s"\n' "$final_package"
    printf 'where <profile> was made once with: xcrun notarytool store-credentials\n'
    printf 'Or open it in Notarize.app, with "Sign before submitting" turned off.\n'
else
    printf 'NOT signed and NOT notarized. Do not distribute this package.\n'
fi
PB_SIGN
    } > "$script_path" || return 1
    return 0
}

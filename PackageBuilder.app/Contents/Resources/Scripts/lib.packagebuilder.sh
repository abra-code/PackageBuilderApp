#!/bin/sh
# lib.packagebuilder.sh - Shared functions and variables for PackageBuilder
#
# POSIX sh only (macOS /bin/sh is bash 3.2 in POSIX mode). No [[ ]], no arrays,
# no process substitution, no ${var,,}. Validate with "sh -n", never "bash -n".
#
# The infrastructure layer here (state_dir, pb_*, the omc_dialog_control
# wrappers, append_log, prefs_*, canonical_path) is a copy of the equivalents in
# Notarize.app's lib.notarize.sh. OMC has no mechanism for sharing scripts
# between applets; each block that came from there says so.

# --- OMC environment ---
support_path="$OMC_OMC_SUPPORT_PATH"
app_bundle="$OMC_APP_BUNDLE_PATH"
window_uuid="$OMC_ACTIONUI_WINDOW_UUID"
parent_uuid="$OMC_PARENT_DIALOG_GUID"
cmd_guid="$OMC_CURRENT_COMMAND_GUID"
# Document window UUID: the parent when running inside a child sheet, else self.
document_uuid="${parent_uuid:-$window_uuid}"

# --- OMC support tools (lowercase vars, as in the other applets) ---
dialog_tool="$support_path/omc_dialog_control"
next_cmd="$support_path/omc_next_command"
pasteboard_tool="$support_path/pasteboard"
alert_tool="$support_path/alert"
notify_tool="$support_path/notify"
plister="$support_path/plister"

# System tools are called by absolute path inline (e.g. /bin/cat).

resources_dir="$app_bundle/Contents/Resources"
new_document_template="$resources_dir/NewDocument.json"

# The script Add to PATH ships inside a package, beside the postinstall that
# runs it. It lives outside Scripts/ because it is not a handler: it runs on the
# machine the package is installed on, never in this app.
PB_ADD_TO_PATH_NAME="pb_add_to_path.sh"
PB_ADD_TO_PATH_SCRIPT="$resources_dir/InstallerScripts/$PB_ADD_TO_PATH_NAME"

# --- Debug logging ------------------------------------------------------------
# Silent unless the flag file exists, so a shipped applet writes nothing. The log
# lives under TMPDIR rather than /tmp: /tmp is world-writable, so on a shared
# machine another user could pre-create the log as a symlink and have this app
# append document paths wherever this user can write.
# Turn on with: touch "$TMPDIR/packagebuilder_debug"
dbg_flag="${TMPDIR:-/tmp}/packagebuilder_debug"
dbg_log="${TMPDIR:-/tmp}/packagebuilder_debug.log"

dbg() {
    [ -f "$dbg_flag" ] || return 0
    printf '%s %s\n' "$(/bin/date '+%H:%M:%S')" "$*" >> "$dbg_log"
}

# Log the OMC context a handler was invoked with.
dbg_context() {
    local handler_name="$1"
    [ -f "$dbg_flag" ] || return 0
    dbg "=== $handler_name"
    dbg "    OMC_OBJ_PATH=[$OMC_OBJ_PATH]"
    dbg "    OMC_DLG_SAVE_AS_PATH=[$OMC_DLG_SAVE_AS_PATH]"
    dbg "    window=[$window_uuid] parent=[$parent_uuid] doc=[$document_uuid]"
    dbg "    trigger_view=[$OMC_ACTIONUI_TRIGGER_VIEW_ID]"
}

# --- View ids (match the ids in Base.lproj/PackageBuilder.json) ---------------
BUILD_BTN_ID=30
STOP_BTN_ID=31
ACTIONS_MENU_ID=32
NOTARIZE_BTN_ID=33
TABVIEW_ID=40

PAYLOAD_TABLE_ID=100
PAYLOAD_ADD_ID=101
PAYLOAD_REMOVE_ID=102
PAYLOAD_UP_ID=103
PAYLOAD_DOWN_ID=104
ARTIFACTS_DIR_ID=105
ARTIFACTS_BROWSE_ID=106
PAYLOAD_SCAN_ID=107

SOURCE_ID=110
SOURCE_BROWSE_ID=111
DESTINATION_ID=112
OWNER_ID=113
GROUP_ID=114
MODE_ID=115
VERIFY_UNIVERSAL_ID=116
VERIFY_SIGNED_ID=117
VERIFY_HARDENED_ID=118
VERIFY_TIMESTAMP_ID=119
VERSION_FLAG_ID=120
DESTINATION_MENU_ID=121

# The payload table's hidden index column (1-based, past the two visible ones).
PAYLOAD_INDEX_COLUMN=3

# One id per item of the destination presets menu, so the item that fired says
# which directory was chosen.
PRESET_APPLICATIONS_ID=1211
PRESET_USR_LOCAL_BIN_ID=1212
PRESET_FRAMEWORKS_ID=1213
PRESET_APP_SUPPORT_ID=1214
PRESET_LAUNCHDAEMONS_ID=1215
PRESET_LAUNCHAGENTS_ID=1216
PRESET_PREFPANES_ID=1217

NAME_ID=129
IDENTIFIER_ID=130
VERSION_ID=131
READ_VERSION_ID=132
INSTALL_LOCATION_ID=133
AUTH_ID=134
OVERWRITE_ID=135
RELOCATABLE_ID=136
PREINSTALL_ID=137
POSTINSTALL_ID=139

TITLE_ID=150
MIN_OS_ID=151
READ_MINOS_ID=152
ARCH_ARM64_ID=153
ARCH_X86_64_ID=154
CUSTOMIZE_ID=155
REQUIRE_SCRIPTS_ID=166
DOMAIN_ID=167
README_ID=156
LICENSE_ID=158
WELCOME_ID=160
CONCLUSION_ID=162
BACKGROUND_ID=164

OUTPUT_DIR_ID=170
PACKAGE_NAME_ID=172
IDENTITY_PICKER_ID=174
APPLICATION_IDENTITY_ID=176

# The component list in the sidebar and its button strip, plus the three
# component fields that had no control before there was a list to tell one
# component from another. 185 is deliberately unused: it is where a Duplicate
# button belongs if the strip ever grows one, and keeping it beside its
# neighbors is worth more than closing the gap.
COMPONENT_TABLE_ID=180
COMPONENT_ADD_ID=181
COMPONENT_REMOVE_ID=182
COMPONENT_UP_ID=183
COMPONENT_DOWN_ID=184
COMPONENT_TITLE_ID=186
COMPONENT_DESCRIPTION_ID=187
COMPONENT_SELECTED_ID=188
COMPONENT_VERSION_ID=189
# What the version field would inherit, shown beside it. Inheritance is the
# common case and it is invisible in an empty field, which for a VERSION is not
# a detail: it is the number the receipt database records.
COMPONENT_VERSION_HINT_ID=190
# The disclosure holding the settings most components never change, and the note
# saying when the two installer-choice controls inside it have no effect.
COMPONENT_OPTIONS_ID=191
COMPONENT_CHOICE_NOTE_ID=192
# The folder a component puts on the user's PATH (ADD_TO_PATH).
ADD_TO_PATH_ID=193

# The component table's hidden index column (1-based, past the two visible ones).
COMPONENT_INDEX_COLUMN=3

# The Build tab, by its 0-based index in the TabView. A stage that starts
# reporting switches to it, because the log is no longer a pane that is always
# on screen.
BUILD_TAB_INDEX=3

STATUS_ID=220
PROGRESS_ID=221
LOG_ID=222
REVEAL_BTN_ID=223

# --- State directory ----------------------------------------------------------
# Per-window scratch: model.json, doc_path.txt, doc_hash.txt, dirty.txt,
# run.log. Created lazily on first use. (Idiom from lib.notarize.sh.)
state_dir() {
    local dir="${TMPDIR:-/tmp}/packagebuilder-state-${document_uuid}"
    /bin/mkdir -p "$dir"
    printf '%s' "$dir"
}

model_file() {
    printf '%s/model.json' "$(state_dir)"
}

has_model() {
    [ -f "$(model_file)" ]
}

# --- Pasteboard (cross-script flags, keyed by document uuid) ------------------
# From lib.notarize.sh; the key is suffixed here rather than at each call site.
pb_get() {
    local flag_name="$1"
    "$pasteboard_tool" "${flag_name}_${document_uuid}" get 2>/dev/null
}

pb_set() {
    local flag_name="$1" flag_value="$2"
    printf '%s' "$flag_value" | "$pasteboard_tool" "${flag_name}_${document_uuid}" set
}

# --- Window control -----------------------------------------------------------
# set_value, set_property, enable_view, show_view, set_status and show_progress
# are NOT defined here. They are the presentation layer, and there are two
# implementations of it: lib.packagebuilder.window.sh draws in the window,
# lib.packagebuilder.console.sh writes to a terminal for the agent CLI. Every
# frontend sources exactly one of them after this file.
#
# They were defined here until 2026-08-07, and the CLI had to redefine all six
# after sourcing to stop them talking to a window that does not exist. Splitting
# them out is what lets the CLI and the app share the pipeline itself rather
# than the CLI carrying a second copy of it.
#
# The readers below stay here: they take their values from the environment OMC
# set up, so they answer the same way with or without a window.

# Read a view's current value out of the environment. Arguments: view id.
# The caller must have established that the id is numeric - it is interpolated
# into the eval'd text. (The value itself is expanded inside the eval's double
# quotes and is never re-evaluated.)
view_value() {
    local view_id="$1"
    eval "printf '%s' \"\$OMC_ACTIONUI_VIEW_${view_id}_VALUE\""
}

# Escape a value for a JSON string literal. Backslash first, or the backslashes
# the quote escape introduces would be escaped a second time. Used to build the
# options fragment omc_set_property parses - an identity name is user data as
# far as this app is concerned, and one containing a quote would otherwise
# produce a fragment the parser rejects and a picker that silently keeps its
# placeholder.
json_escape() {
    local text="$1"
    text="$(str_replace "$text" '\' '\\')"
    text="$(str_replace "$text" '"' '\"')"
    printf '%s' "$text"
}

# Read one column of a table's selected row out of the environment. Columns are
# 1-based here and 0 means "the whole row, tab-joined" - the opposite base to
# omc_select_row's 0-based row index. Both arguments are interpolated into the
# eval, so callers pass the numeric constants from this file and nothing else.
table_column_value() {
    local view_id="$1" column="$2"
    eval "printf '%s' \"\$OMC_ACTIONUI_TABLE_${view_id}_COLUMN_${column}_VALUE\""
}

# Print "true"/"false" for a "1"/"0" flag. ActionUI's Bool elements accept only
# the strings "true" and "false" through setElementValueFromString; anything
# else, "1" and "0" included, is logged and discarded
# (ActionUI/Common/ActionUIModel.swift, valueType == Bool.self). Reading back
# gives boolValue.description, so the two directions do not use the same words.
bool_str() {
    local flag="$1"
    if [ "$flag" = "1" ]; then printf 'true'; else printf 'false'; fi
}

# --- Log ----------------------------------------------------------------------
# clear_log, append_log and append_log_file are part of the presentation layer
# too - what "the log" is differs between a TextEditor and a terminal - so they
# live in lib.packagebuilder.window.sh and lib.packagebuilder.console.sh beside
# the view wrappers. Both write $(state_dir)/run.log, which is the part the
# pipeline reads back.

# --- Preferences (read/written with plister; from lib.notarize.sh) -----------
prefs_dir="$HOME/Library/Application Support/PackageBuilder"
prefs_file="$prefs_dir/prefs.plist"

prefs_ensure() {
    /bin/mkdir -p "$prefs_dir"
    if [ ! -f "$prefs_file" ]; then
        "$plister" set dict "$prefs_file" /
    fi
}

prefs_get() {
    local pref_name="$1"
    "$plister" get value "$prefs_file" "/$pref_name" 2>/dev/null
}

prefs_set() {
    local pref_name="$1" pref_value="$2"
    prefs_ensure
    "$plister" set string "$pref_value" "$prefs_file" "/$pref_name"
}

# The two defaults. Both answer the same question - "the last time I set this
# up by hand, what did I choose?" - for the two fields a new project cannot
# guess and every project in one workflow shares.
PREF_DEFAULT_IDENTITY="default_installer_identity"
PREF_DEFAULT_OUTPUT_DIR="default_output_dir"

# Remember an identity the user deliberately picked, so the next new project
# starts with it. Only the picker calls this; a value that arrived by opening a
# document is that document's choice, not a preference.
remember_default_identity() {
    local identity="$1"
    [ -n "$identity" ] || return 0
    prefs_set "$PREF_DEFAULT_IDENTITY" "$identity"
    return 0
}

# The same for an output folder, and it must be stored ABSOLUTE. The document
# keeps this field relative when the folder sits below the project,
# and a preference is read by projects that have no relation to that one - a
# remembered "build" would resolve against whichever document asked next.
remember_default_output_dir() {
    local folder="$1"
    [ -n "$folder" ] || return 0
    [ -d "$folder" ] || return 0
    case "$folder" in
        /*) ;;
        *) return 0 ;;
    esac
    prefs_set "$PREF_DEFAULT_OUTPUT_DIR" "$folder"
    return 0
}

# Seed a brand-new document from the remembered defaults.
#
# Deliberately not part of new_document, which the agent CLI also calls: a
# headless "pkgbuilder new" in a CI job must produce the same document on every
# machine, and inheriting whichever identity the developer at the keyboard last
# clicked is the opposite of that. The window is where a person's habits belong.
#
# Nothing here marks the document dirty. These are not edits - the user has not
# touched anything yet - and a fresh window that asks to be saved on close is a
# nuisance. Nothing is lost by discarding them either: they came from the
# preferences and the next new document gets them again.
#
# Each default is applied only when it still refers to something real. A stale
# identity would seed a project that fails its signing precondition, and a
# deleted folder one that fails its output precondition, in both cases for a
# choice the user made months ago and did not repeat here.
apply_new_document_defaults() {
    local identity="$(prefs_get "$PREF_DEFAULT_IDENTITY")"
    local output_dir="$(prefs_get "$PREF_DEFAULT_OUTPUT_DIR")"

    if [ -n "$identity" ] && [ -z "$(model_get /SIGNING/INSTALLER_IDENTITY)" ]; then
        if list_installer_identities | /usr/bin/grep -q -x -F -e "$identity"; then
            model_set /SIGNING/INSTALLER_IDENTITY "$identity"
        else
            dbg "defaults: remembered identity [$identity] is not in this keychain"
        fi
    fi

    if [ -n "$output_dir" ] && [ -z "$(model_get /PROJECT/OUTPUT_DIR)" ]; then
        if [ -d "$output_dir" ]; then
            model_set /PROJECT/OUTPUT_DIR "$output_dir"
        else
            dbg "defaults: remembered output folder [$output_dir] is gone"
        fi
    fi
    return 0
}

# --- Model access -------------------------------------------------------------
# The model is a file and the window is a projection of it.

# Print a value from the model. Arguments: key path (e.g. /PROJECT/VERSION)
model_get() {
    local key_path="$1"
    "$plister" get value "$(model_file)" "$key_path" 2>/dev/null
}

# Print the plist type at a key path, or nothing when it does not exist.
model_type() {
    local key_path="$1"
    "$plister" get type "$(model_file)" "$key_path" 2>/dev/null
}

# Write a string into the model. Returns plister's status: "set" creates a
# missing leaf, but FAILS when any parent container is absent, so the status is
# the only way to know the value landed. model_normalize makes every container
# exist, and this status is the backstop for anything it missed.
# Arguments: key path, value
model_set() {
    local key_path="$1" new_value="$2"
    "$plister" set string "$new_value" "$(model_file)" "$key_path"
}

# Write a bool into the model. Same status contract as model_set.
# Arguments: key path, "1"/"0"/true/false
model_set_bool() {
    local key_path="$1" flag="$2"
    local stored
    case "$flag" in
        1|true|TRUE|YES) stored=true ;;
        *) stored=false ;;
    esac
    "$plister" set bool "$stored" "$(model_file)" "$key_path"
}

# Print "1" or "0" for a model bool. Arguments: key path
model_get_bool() {
    local key_path="$1"
    case "$(model_get "$key_path")" in
        1|true|TRUE|YES) printf '1' ;;
        *) printf '0' ;;
    esac
}

# Print "true"/"false" for a model bool, ready for a Toggle. Arguments: key path
model_get_bool_str() {
    local key_path="$1"
    bool_str "$(model_get_bool "$key_path")"
}

# Print the element count of a model array (0 when absent). Arguments: key path
model_count() {
    local key_path="$1"
    local element_count="$("$plister" get count "$(model_file)" "$key_path" 2>/dev/null)"
    case "$element_count" in
        ''|*[!0-9]*) element_count=0 ;;
    esac
    printf '%s' "$element_count"
}

# --- Model serialization ------------------------------------------------------
# Every edit is a read-modify-write of the whole model file, and control events
# arrive concurrently - tabbing quickly from one field to the next can start the
# second handler's read before the first has written. plister's write is atomic
# (NSDataWritingAtomic) so the file cannot be corrupted, but an edit can be lost,
# so the read-modify-write is serialized. mkdir is the atomic primitive.
model_lock() {
    local lock_dir="$(state_dir)/model.lock"
    local attempt=0 holder_pid
    while [ "$attempt" -lt 120 ]; do
        if /bin/mkdir "$lock_dir" 2>/dev/null; then
            # Written after the mkdir, so a waiter can briefly see the lock with
            # no pid in it. That reads as "holder unknown", which is the safe
            # answer - the branch below does nothing without a pid.
            printf '%s' "$$" > "$lock_dir/holder.pid"
            return 0
        fi
        # A lock whose holder is gone belongs to a handler that died between
        # taking it and releasing it. The test is liveness, not age: a large
        # drop legitimately holds the lock for many seconds - each item costs a
        # dozen plister calls plus a "file" and a "vtool" - and an age-based
        # break would cut the lock out from under a holder that is still
        # working, which is worse than the wedge it is trying to fix.
        #
        # An age-based break was what this used to attempt, and it never ran at
        # all: BSD find rejects a fractional -mmin ("illegal trailing
        # character") and the error went to /dev/null, so a dead holder wedged
        # every later edit in the window until it was closed. Found in review,
        # 2026-08-06.
        holder_pid="$(/bin/cat "$lock_dir/holder.pid" 2>/dev/null)"
        case "$holder_pid" in
            ''|*[!0-9]*) ;;
            *)
                if ! /bin/kill -0 "$holder_pid" 2>/dev/null; then
                    dbg "model_lock: breaking a lock left by dead pid $holder_pid"
                    /bin/rm -rf "$lock_dir" 2>/dev/null
                fi
                ;;
        esac
        /bin/sleep 0.05
        attempt=$((attempt + 1))
    done
    return 1
}

model_unlock() {
    local lock_dir="$(state_dir)/model.lock"
    /bin/rm -f "$lock_dir/holder.pid" 2>/dev/null
    /bin/rmdir "$lock_dir" 2>/dev/null
    return 0
}

# --- Model shape --------------------------------------------------------------
# Raised by the ensure_* helpers when a write into the model file fails, and
# read by model_normalize.
#
# A write fails for one reason that matters: the model file could not be
# written. The normalizer issues dozens of writes in a row, so discarding the
# status meant one unwritable model file produced one complaint per call - a
# wall of identical "could not save the result plist file" lines - and then a
# document that reached disk missing most of its keys. The flag short-circuits
# every later write, so the first failure is reported once and stops the run.
PB_MODEL_WRITE_FAILED=0

# Create a missing container. Arguments: parent key path, key or index, dict|array
ensure_container() {
    [ "$PB_MODEL_WRITE_FAILED" -eq 0 ] || return 1
    local parent_path="$1" key="$2" kind="$3"
    local child_path="${parent_path%/}/$key"
    local write_status
    if [ -n "$(model_type "$child_path")" ]; then
        return 0
    fi
    "$plister" insert "$key" "$kind" "$(model_file)" "$parent_path"
    write_status=$?
    if [ "$write_status" -ne 0 ]; then
        PB_MODEL_WRITE_FAILED=1
    fi
    return "$write_status"
}

# Give a missing scalar its default. Arguments: key path, default value
ensure_string() {
    [ "$PB_MODEL_WRITE_FAILED" -eq 0 ] || return 1
    local key_path="$1" default_value="$2"
    local write_status
    if [ -n "$(model_type "$key_path")" ]; then
        return 0
    fi
    model_set "$key_path" "$default_value"
    write_status=$?
    if [ "$write_status" -ne 0 ]; then
        PB_MODEL_WRITE_FAILED=1
    fi
    return "$write_status"
}

ensure_bool() {
    [ "$PB_MODEL_WRITE_FAILED" -eq 0 ] || return 1
    local key_path="$1" default_flag="$2"
    local write_status
    if [ -n "$(model_type "$key_path")" ]; then
        return 0
    fi
    model_set_bool "$key_path" "$default_flag"
    write_status=$?
    if [ "$write_status" -ne 0 ]; then
        PB_MODEL_WRITE_FAILED=1
    fi
    return "$write_status"
}

# Bring a just-loaded model up to the shape every handler assumes.
#
# load_document accepts any file carrying a numeric FORMAT_VERSION, so a
# hand-written, truncated, or older-format project can arrive missing whole
# subtrees. That matters because plister's "set" cannot create intermediate
# containers: writing /DISTRIBUTION/RESOURCES/README into a document with no
# DISTRIBUTION fails, and without this the field would show the typed text while
# the document never received it.
#
# Only containers, defaults for absent scalars, and out-of-range enum values are
# touched - nothing a document actually says is overwritten. The document is
# still marked clean afterwards: what was added is exactly what the window would
# display anyway, and it reaches the file on the next ordinary save.
model_normalize() {
    PB_MODEL_WRITE_FAILED=0
    ensure_container / PROJECT dict
    ensure_container / COMPONENTS array
    if [ -z "$(model_type /COMPONENTS/0)" ]; then
        "$plister" insert 0 dict "$(model_file)" /COMPONENTS
        if [ $? -ne 0 ]; then
            PB_MODEL_WRITE_FAILED=1
        fi
    fi
    ensure_container / DISTRIBUTION dict
    ensure_container /DISTRIBUTION RESOURCES dict
    ensure_container /DISTRIBUTION HOST_ARCHITECTURES array
    ensure_container / SIGNING dict

    ensure_string /PROJECT/NAME ""
    ensure_string /PROJECT/VERSION ""
    ensure_string /PROJECT/MIN_OS_VERSION ""
    ensure_string /PROJECT/ARTIFACTS_DIR ""
    ensure_string /PROJECT/OUTPUT_DIR ""
    ensure_string /PROJECT/PACKAGE_NAME '${NAME}_${VERSION}.pkg'
    ensure_string /DISTRIBUTION/TITLE ""
    # Absent means the package installs for the system, which is what every
    # document written before the key existed has always built.
    ensure_string /DISTRIBUTION/DOMAIN system
    ensure_string /DISTRIBUTION/RESOURCES/README ""
    ensure_string /DISTRIBUTION/RESOURCES/LICENSE ""
    ensure_string /DISTRIBUTION/RESOURCES/WELCOME ""
    ensure_string /DISTRIBUTION/RESOURCES/CONCLUSION ""
    ensure_string /DISTRIBUTION/RESOURCES/BACKGROUND ""
    ensure_bool /SIGNING/ENABLED 1
    ensure_string /SIGNING/INSTALLER_IDENTITY ""
    # Empty means artifacts are packaged as they are, which is what every
    # document written before the key existed has always done.
    ensure_string /SIGNING/APPLICATION_IDENTITY ""

    case "$(model_get /DISTRIBUTION/CUSTOMIZE)" in
        never|allow|always) ;;
        *) model_set /DISTRIBUTION/CUSTOMIZE never ;;
    esac

    normalize_components

    # Non-zero only when a write into the model file failed, which means the
    # document in memory is incomplete and must not be presented as one.
    if [ "$PB_MODEL_WRITE_FAILED" -ne 0 ]; then
        return 1
    fi
    return 0
}

# Give every component the keys the window reads and the build writes, for each
# element the document actually has rather than for element 0 alone. Same
# contract as the rest of model_normalize: absent keys get a default, present
# keys are left exactly as the document has them.
normalize_components() {
    local total="$(component_count)"
    local component_index=0
    # The two defaults that depend on who the package installs for. A per-user
    # package cannot ask for a password and has no "/" to install into, so a
    # component added to one must not arrive carrying a system component's
    # defaults, which the build would then refuse.
    local default_location="$(domain_root)"
    local default_auth=Root
    [ "$(install_domain)" != "user" ] || default_auth=User
    while [ "$component_index" -lt "$total" ]; do
        ensure_container "/COMPONENTS/$component_index" PAYLOAD array
        ensure_string "/COMPONENTS/$component_index/IDENTIFIER" ""
        # Empty means "the project's version" - see component_version.
        ensure_string "/COMPONENTS/$component_index/VERSION" ""
        ensure_string "/COMPONENTS/$component_index/INSTALL_LOCATION" "$default_location"
        ensure_string "/COMPONENTS/$component_index/PREINSTALL" ""
        ensure_string "/COMPONENTS/$component_index/POSTINSTALL" ""
        ensure_string "/COMPONENTS/$component_index/ADD_TO_PATH" ""
        ensure_string "/COMPONENTS/$component_index/TITLE" ""
        ensure_string "/COMPONENTS/$component_index/DESCRIPTION" ""
        ensure_bool "/COMPONENTS/$component_index/OVERWRITE_PERMISSIONS" 0
        ensure_bool "/COMPONENTS/$component_index/RELOCATABLE" 0
        # SELECTED defaults to on. A component the document does not speak about
        # is one the installer must still install: defaulting it off would make
        # adding CUSTOMIZE="allow" to a working project silently stop shipping
        # every part of it.
        ensure_bool "/COMPONENTS/$component_index/SELECTED" 1

        # Enum fields feed Pickers whose value channel is the option tag. A value
        # with no matching tag leaves the Picker on its previous selection, fires
        # no action, and survives into the Distribution XML - so an out-of-range
        # value is replaced by the default here. The .pkgproj import produces
        # exactly this case: its AUTHENTICATION is the integer 1, not "Root".
        case "$(model_get "/COMPONENTS/$component_index/AUTH")" in
            Root|User) ;;
            *) model_set "/COMPONENTS/$component_index/AUTH" "$default_auth" ;;
        esac

        normalize_payload_entries "$component_index"
        component_index=$((component_index + 1))
    done
    return 0
}

# Give every payload entry the fields the inspector reads and the build writes.
# Same contract as the rest of model_normalize: absent keys get a default,
# present keys are left exactly as the document has them. Without this an entry
# written by hand as {"SOURCE":..,"DESTINATION":..} - which is what the README's
# own example looks like - shows an empty Owner field that cannot be typed into,
# because plister "set" fails on a key whose parent dict it has to invent.
#
# MODE defaults to 0755 rather than 0644: an entry that omitted it came from a
# document that did not care, and every artifact in this workflow so far is an
# executable or a bundle. A plain data file added through the UI gets 0644 from
# guess_mode at the moment it is added, so this default is only ever seen by
# hand-written documents.
# Arguments: optional component index, defaulting to the current one.
normalize_payload_entries() {
    local component_index="$1"
    [ -n "$component_index" ] || component_index="$PB_COMPONENT_INDEX"
    local base="/COMPONENTS/$component_index/PAYLOAD"
    local entry_count="$(model_count "$base")"
    local index=0
    while [ "$index" -lt "$entry_count" ]; do
        ensure_string "$base/$index/SOURCE" ""
        ensure_string "$base/$index/DESTINATION" ""
        ensure_string "$base/$index/OWNER" root
        ensure_string "$base/$index/GROUP" wheel
        ensure_string "$base/$index/MODE" 0755
        index=$((index + 1))
    done
    return 0
}

# --- Document state -----------------------------------------------------------
doc_path() {
    local f="$(state_dir)/doc_path.txt"
    [ -f "$f" ] && /bin/cat "$f"
    return 0
}

# Recorded absolute. The window always hands over an absolute path, but the CLI
# passes whatever was typed, and every relative value in the document is
# resolved against document_dir: with "installer/x.pkgbld" typed from the
# folder above, ARTIFACTS_DIR "artifacts" became "installer/artifacts", and
# resolve_stored_path then put document_dir in front of that a second time -
# "installer/installer/artifacts/...". Only the folder is resolved; the file's
# own name is kept, so a document reached through a link keeps its name.
set_doc_path() {
    local path="$1"
    # Set only when the path is relative and its folder resolves.
    local folder
    case "$path" in
        ''|/*) ;;
        *)
            folder="$(CDPATH= cd -P -- "$(/usr/bin/dirname -- "$path")" 2>/dev/null && /bin/pwd -P)"
            if [ -n "$folder" ]; then
                path="$folder/$(/usr/bin/basename -- "$path")"
            else
                path="$(/bin/pwd -P)/$path"
            fi
            ;;
    esac
    printf '%s' "$path" > "$(state_dir)/doc_path.txt"
}

# SHA-256 of a file, or empty when it cannot be read.
file_hash() {
    local path="$1"
    [ -f "$path" ] || return 0
    /usr/bin/shasum -a 256 "$path" 2>/dev/null | /usr/bin/awk '{print $1}'
}

store_doc_hash() {
    local path="$1"
    printf '%s' "$(file_hash "$path")" > "$(state_dir)/doc_hash.txt"
}

stored_doc_hash() {
    local f="$(state_dir)/doc_hash.txt"
    [ -f "$f" ] && /bin/cat "$f"
    return 0
}

is_dirty() {
    local f="$(state_dir)/dirty.txt"
    [ -f "$f" ] || return 1
    [ "$(/bin/cat "$f")" = "1" ]
}

mark_dirty() {
    printf '1' > "$(state_dir)/dirty.txt"
    refresh_window_title
}

mark_clean() {
    printf '0' > "$(state_dir)/dirty.txt"
    refresh_window_title
}

# Set the window title from the document path, or "Untitled" for a new one.
# setTitleWithRepresentedFilename: gives the window its proxy icon and the
# standard document title menu but says nothing about unsaved changes, so
# setDocumentEdited: carries that; an unsaved document has no file to represent
# and carries the edited state in the title text instead.
refresh_window_title() {
    local p="$(doc_path)"
    local edited=0
    is_dirty && edited=1
    if [ -n "$p" ]; then
        "$dialog_tool" "$document_uuid" omc_window omc_invoke \
            setTitleWithRepresentedFilename: "$p"
        "$dialog_tool" "$document_uuid" omc_window omc_invoke \
            setDocumentEdited: "$edited"
    elif [ "$edited" = "1" ]; then
        "$dialog_tool" "$document_uuid" omc_window "Untitled - Edited"
    else
        "$dialog_tool" "$document_uuid" omc_window "Untitled"
    fi
    return 0
}

document_name() {
    local p="$(doc_path)"
    if [ -n "$p" ]; then
        /usr/bin/basename "$p"
    else
        printf 'Untitled'
    fi
}

# --- Loading and saving -------------------------------------------------------
# Start a new empty document in this window's state directory.
new_document() {
    /bin/cp "$new_document_template" "$(model_file)" || return 1
    # The template is meant to be complete, and normalizing it should therefore
    # change nothing. It runs anyway because an opened document gets this and a
    # new one did not, so the two could drift - and they did: the three keys a
    # component gained for the choice list were added to normalize and not to
    # the template, and every File > New document went without them until a
    # build read one back as false.
    model_normalize
    set_doc_path ""
    printf '' > "$(state_dir)/doc_hash.txt"
    mark_clean
    return 0
}

# Load a document from disk into the model. Arguments: path.
# Returns non-zero when the file is not a readable PackageBuilder project - a
# foreign or malformed JSON file is rejected before it can half-replace the
# model, so a failed open leaves the window showing what it showed before.
#
# The document is staged as .json before plister sees it, and that stays true
# now that plister can read a .pkgbld in place. The staging does
# two jobs the in-place read does not:
#
#   - it is what makes the rejection total. The probe runs on the copy, so a
#     foreign file has not touched the live model at the point it fails, and the
#     adoption is a single mv rather than a cp that can half-finish.
#   - ".json" forces the JSON parse. The model pipeline is JSON throughout, so a
#     .pkgbld that happened to hold a plist has to be refused HERE. Read in
#     place it would parse, pass this probe, and land in model.json, where every
#     later read fails because that name forces JSON - a document that opens
#     blank instead of one that is honestly refused.
load_document() {
    local path="$1"
    [ -f "$path" ] || return 1
    local incoming="$(state_dir)/incoming.json"
    /bin/rm -f "$incoming"
    /bin/cp "$path" "$incoming" || return 1
    local format_version="$("$plister" get value "$incoming" /FORMAT_VERSION 2>/dev/null)"
    case "$format_version" in
        ''|*[!0-9]*) /bin/rm -f "$incoming"; return 1 ;;
    esac
    /bin/mv -f "$incoming" "$(model_file)" || return 1
    model_normalize
    set_doc_path "$path"
    store_doc_hash "$path"
    mark_clean
    return 0
}

# Write the model to a path and adopt it as the document. Prints the path
# actually written and returns 0 only when the document really is on disk.
# Arguments: path
save_document() {
    local dest="$1"
    # Case-insensitive, so a document the user opened as Widget.PKGBLD is saved
    # back over itself instead of turning into Widget.PKGBLD.pkgbld and leaving
    # the file they opened stale. LaunchServices matches an extension tag
    # case-insensitively, so .PKGBLD really is one of these documents and really
    # does reach here. The .pkg arms elsewhere enumerate their three plausible
    # spellings; six characters is sixty-four, so fold instead. LC_ALL=C keeps
    # tr to ASCII, and the X sentinel keeps command substitution from eating a
    # trailing newline in the name and matching the wrong arm.
    case "$(printf '%sX' "$dest" | LC_ALL=C /usr/bin/tr 'A-Z' 'a-z')" in
        *.pkgbldx) ;;
        *) dest="${dest}.pkgbld" ;;
    esac
    # A destination that exists as something other than a plain file must be
    # refused here: "mv -f file dir" moves the file *into* the directory and
    # returns 0, which would report success while the document went somewhere
    # else entirely and the window went clean.
    if [ -e "$dest" ] && [ ! -f "$dest" ]; then
        return 1
    fi
    local dir="$(/usr/bin/dirname "$dest")"
    local base="$(/usr/bin/basename "$dest")"
    if [ ! -d "$dir" ]; then
        /bin/mkdir -p "$dir" || return 1
    fi
    # Write through a temp file in the destination directory and rename, so an
    # interrupted save cannot leave a truncated project where a working one was.
    # The pid keeps two windows saving to one destination from sharing a temp.
    local tmp="$dir/.${base}.$$.pbsaving"
    /bin/rm -f "$tmp"
    if ! /bin/cp "$(model_file)" "$tmp"; then
        /bin/rm -f "$tmp"
        return 1
    fi
    if ! /bin/mv -f "$tmp" "$dest"; then
        /bin/rm -f "$tmp"
        return 1
    fi
    # Nothing below may report success without a readable file at the
    # destination: an empty hash would also disable external-change detection
    # for the rest of the session.
    if [ ! -f "$dest" ] || [ -z "$(file_hash "$dest")" ]; then
        return 1
    fi
    set_doc_path "$dest"
    store_doc_hash "$dest"
    mark_clean
    printf '%s' "$dest"
    return 0
}

# --- Projecting the model into the window ------------------------------------
# Push every model field into its control. Guarded by the loading flag so a
# programmatic write cannot be mistaken for a user edit by field.changed.
push_model_to_window() {
    # The flag holds the time it was set, so a handler killed mid-push cannot
    # latch it on and silently swallow every later edit (see loading_in_progress).
    pb_set pb_loading "$(/bin/date '+%s')"

    set_value "$ARTIFACTS_DIR_ID" "$(model_get /PROJECT/ARTIFACTS_DIR)"
    set_value "$NAME_ID" "$(model_get /PROJECT/NAME)"
    set_value "$VERSION_ID" "$(model_get /PROJECT/VERSION)"

    set_value "$TITLE_ID" "$(model_get /DISTRIBUTION/TITLE)"
    set_value "$MIN_OS_ID" "$(model_get /PROJECT/MIN_OS_VERSION)"
    set_value "$ARCH_ARM64_ID" "$(bool_str "$(has_architecture arm64)")"
    set_value "$ARCH_X86_64_ID" "$(bool_str "$(has_architecture x86_64)")"
    set_value "$CUSTOMIZE_ID" "$(model_get /DISTRIBUTION/CUSTOMIZE)"
    set_value "$DOMAIN_ID" "$(install_domain)"
    set_value "$REQUIRE_SCRIPTS_ID" "$(model_get_bool_str /DISTRIBUTION/REQUIRE_SCRIPTS)"
    set_value "$README_ID" "$(model_get /DISTRIBUTION/RESOURCES/README)"
    set_value "$LICENSE_ID" "$(model_get /DISTRIBUTION/RESOURCES/LICENSE)"
    set_value "$WELCOME_ID" "$(model_get /DISTRIBUTION/RESOURCES/WELCOME)"
    set_value "$CONCLUSION_ID" "$(model_get /DISTRIBUTION/RESOURCES/CONCLUSION)"
    set_value "$BACKGROUND_ID" "$(model_get /DISTRIBUTION/RESOURCES/BACKGROUND)"

    set_value "$OUTPUT_DIR_ID" "$(model_get /PROJECT/OUTPUT_DIR)"
    set_value "$PACKAGE_NAME_ID" "$(model_get /PROJECT/PACKAGE_NAME)"

    # The component list, the component fields and the payload table all follow
    # from which component is current, so one call fills all three. A document
    # reopened in the same session comes back to the component it was left on;
    # anything else resolves to the first.
    repopulate_components "$(stored_component_index)"
    enable_view "$COMPONENT_ADD_ID" 1
    enable_view "$PAYLOAD_ADD_ID" 1
    enable_view "$PAYLOAD_SCAN_ID" 1
    # The Actions menu is enabled as a whole once there is a document; the items
    # belonging to later phases carry their own "disabled" in the window JSON.
    enable_view "$ACTIONS_MENU_ID" 1
    enable_view "$BUILD_BTN_ID" 1

    # The picker's options come from the keychain, so they are filled in here
    # rather than declared in the window JSON. This also selects the identity
    # the document names, which is why it runs inside the loading guard.
    refresh_identity_picker
    refresh_application_identity_picker

    # Both start off: Reveal has nothing to reveal until a build succeeds, and
    # Notarize has nothing to hand over.
    show_view "$REVEAL_BTN_ID" 0
    enable_view "$NOTARIZE_BTN_ID" 0

    pb_set pb_loading ""
    return 0
}

# Succeed while a push_model_to_window is in flight. The flag carries the epoch
# second it was set; a value older than the window below is treated as debris
# from a handler that died rather than as a push still running, because latching
# it on would make every later edit vanish with no symptom.
loading_in_progress() {
    local flag="$(pb_get pb_loading)"
    case "$flag" in
        ''|*[!0-9]*) return 1 ;;
    esac
    local now="$(/bin/date '+%s')"
    [ "$((now - flag))" -lt 10 ]
}

# Print "1" when an architecture is listed in DISTRIBUTION/HOST_ARCHITECTURES.
# Arguments: architecture name
has_architecture() {
    local wanted_arch="$1"
    local arch_count="$(model_count /DISTRIBUTION/HOST_ARCHITECTURES)"
    local index=0
    while [ "$index" -lt "$arch_count" ]; do
        if [ "$(model_get "/DISTRIBUTION/HOST_ARCHITECTURES/$index")" = "$wanted_arch" ]; then
            printf '1'
            return 0
        fi
        index=$((index + 1))
    done
    printf '0'
}

# Rewrite HOST_ARCHITECTURES from the two toggles' states. The array is replaced
# wholesale rather than edited in place, so the stored order is always the
# declared one and a toggled-off architecture cannot survive as a stale element.
# Returns non-zero if any step failed, so a caller does not mark a document
# dirty for an edit that never landed.
# Arguments: arm64 flag ("1"/"0"), x86_64 flag ("1"/"0")
set_architectures() {
    local want_arm64="$1" want_x86_64="$2"
    local model="$(model_file)"
    "$plister" remove "$model" /DISTRIBUTION/HOST_ARCHITECTURES 2>/dev/null
    "$plister" set array "$model" /DISTRIBUTION/HOST_ARCHITECTURES || return 1
    if [ "$want_arm64" = "1" ]; then
        "$plister" append string arm64 "$model" /DISTRIBUTION/HOST_ARCHITECTURES || return 1
    fi
    if [ "$want_x86_64" = "1" ]; then
        "$plister" append string x86_64 "$model" /DISTRIBUTION/HOST_ARCHITECTURES || return 1
    fi
    return 0
}

# Flatten one value for one table cell.
#
# Rows are tab-joined and newline-separated, so a tab in a path would add a
# field and shift the hidden index column onto the destination - which fails
# the digit check and clears the selection. The row could then never be
# selected, and so never removed or repaired through the UI. A newline would
# split the feed into a phantom row. Both are legal in an APFS filename. This
# is display only; the model keeps the real string.
table_cell() {
    local raw_value="$1"
    printf '%s' "$raw_value" | /usr/bin/tr '\t\n' '  '
}

# The name the payload table shows for a source: its last path component,
# "agent-vm" for "${ARTIFACTS_DIR}/agent-vm" and "Recipes" for "../Recipes/".
# The whole path is in the Source field beside the table, and a column of
# paths that mostly start with the same "${ARTIFACTS_DIR}/" showed nothing but
# that prefix at any usable width. Arguments: the source as stored
artifact_name() {
    local name="$1"
    while :; do
        case "$name" in
            ?*/) name="${name%/}" ;;
            *) break ;;
        esac
    done
    name="${name##*/}"
    [ -n "$name" ] || name="$1"
    printf '%s' "$name"
}

# Fill the payload table from the model: the artifact's name and the
# destination, plus a hidden third column carrying the item's index into the
# current component's PAYLOAD. The mode is shown with the item's details.
# getElementColumnCount counts the data columns, hidden ones included, so the
# index comes back as $OMC_ACTIONUI_TABLE_100_COLUMN_3_VALUE on selection.
populate_payload_table() {
    local entry_count="$(payload_count)"
    local index=0
    # Set once per iteration, so they carry their own "local" up here.
    local artifact destination
    {
        while [ "$index" -lt "$entry_count" ]; do
            artifact="$(table_cell "$(artifact_name "$(payload_get "$index" SOURCE)")")"
            destination="$(table_cell "$(payload_get "$index" DESTINATION)")"
            printf '%s\t%s\t%s\n' "$artifact" "$destination" "$index"
            index=$((index + 1))
        done
    } | "$dialog_tool" "$document_uuid" "$PAYLOAD_TABLE_ID" omc_table_set_rows_from_stdin
}

# ==============================================================================
# Components
# ==============================================================================
# A document holds an array of components, and every accessor here and in the
# payload section below takes the component index as an OPTIONAL trailing
# argument. Omitted, it means "the current component".
#
# That default is the whole reason this seam exists. Every caller written while a
# document held exactly one component keeps addressing the same field it always
# did, unchanged, because the current component of a one-component document is
# element 0. Only the code that genuinely has to touch every component in turn -
# the build pipeline, the schema verifier, the exporter, the importer - passes an
# index, and it is obvious at those call sites that it does.

# The component the accessors address when they are not given one.
#
# A plain shell variable rather than a pasteboard read, because these are called
# several times per payload entry and a pasteboard round trip is a process spawn.
# The persisted selection is resolved into it once per handler by
# load_current_component_index; the build pipeline and the CLI set it or pass an
# index explicitly.
PB_COMPONENT_INDEX=0

# How many components the document has, never less than one.
#
# The floor is here rather than at each call site so that two callers cannot
# disagree about what an empty COMPONENTS array means. It is only ever reachable
# before model_normalize has run - which scaffolds element 0 - and answering 1
# there keeps a loop addressing the element normalize is about to create, which
# is what the single-component code did before there were loops at all.
component_count() {
    local total="$(model_count /COMPONENTS)"
    case "$total" in
        ''|*[!0-9]*|0) total=1 ;;
    esac
    printf '%s' "$total"
}

# Print the model key path of one field of one component.
# Arguments: field (may itself contain a slash), optional component index
component_key() {
    local field="$1" component_index="$2"
    [ -n "$component_index" ] || component_index="$PB_COMPONENT_INDEX"
    printf '/COMPONENTS/%s/%s' "$component_index" "$field"
}

component_get() {
    local field="$1" component_index="$2"
    model_get "$(component_key "$field" "$component_index")"
}

component_set() {
    local field="$1" new_value="$2" component_index="$3"
    model_set "$(component_key "$field" "$component_index")" "$new_value"
}

component_get_bool() {
    local field="$1" component_index="$2"
    model_get_bool "$(component_key "$field" "$component_index")"
}

component_get_bool_str() {
    local field="$1" component_index="$2"
    model_get_bool_str "$(component_key "$field" "$component_index")"
}

component_set_bool() {
    local field="$1" new_value="$2" component_index="$3"
    model_set_bool "$(component_key "$field" "$component_index")" "$new_value"
}

# The title a Distribution choice carries for this component, which is not
# allowed to be empty: productbuild renders an unnamed row in the choice list.
#
# The component's own TITLE when it has one. Otherwise it depends on how many
# components there are, because the honest answer does:
#
# - With one, the distribution title has always labeled the single choice and is
#   still the best name for it. There is nothing to tell apart, and every
#   document written before this key existed reads the same way it always did.
# - With several, one shared title cannot name them all, and the identifier's
#   last element is the closest thing to a name the document is guaranteed to
#   hold.
component_title() {
    local component_index="$1"
    local title="$(component_get TITLE "$component_index")"
    if [ -n "$title" ]; then
        printf '%s' "$title"
        return 0
    fi
    if [ "$(component_count)" -le 1 ]; then
        title="$(model_get /DISTRIBUTION/TITLE)"
        [ -n "$title" ] || title="$(model_get /PROJECT/NAME)"
        printf '%s' "$title"
        return 0
    fi
    local identifier="$(component_get IDENTIFIER "$component_index")"
    case "$identifier" in
        *.*) printf '%s' "${identifier##*.}" ;;
        '')  printf '%s' "$(model_get /PROJECT/NAME)" ;;
        *)   printf '%s' "$identifier" ;;
    esac
}

# The version this component's package carries: its own when it has one, the
# project's otherwise.
#
# The fallback rather than a required field per component, for two reasons. One
# version is the right answer for most projects - a component that does not say
# otherwise is part of the same release as the rest - and every document written
# before this key existed goes on building byte-identical packages.
#
# It is a real per-component value in the format, not a convenience of this app:
# pkgbuild takes --version per component package, the Distribution carries one
# per pkg-ref, and macOS records a version per component in its receipt database,
# which is what "pkgutil --pkg-info" reports and what an updater compares. Two
# components of one product legitimately differ - a 2.4 application beside the
# 1.0 helper tool it has always shipped with.
component_version() {
    local component_index="$1"
    local version="$(component_get VERSION "$component_index")"
    [ -n "$version" ] || version="$(model_get /PROJECT/VERSION)"
    printf '%s' "$version"
}

# --- Which component the window is editing ------------------------------------
# Persisted per document, the same way the payload selection is, and re-checked
# against the current count on every read: a reload or a removal can shrink the
# array under a selection that was valid when it was made, and every caller
# would otherwise address a component that is no longer there.
#
# The sidebar list is what writes it. Every handler that reads or writes a
# component field calls load_current_component_index once, at the top, before it
# touches the model - a handler that forgets edits component 1 no matter which
# row is selected, silently. Tests/10-document.test.sh checks that none of them
# forgets.
stored_component_index() {
    local component_index="$(pb_get pb_current_component_index)"
    case "$component_index" in
        ''|*[!0-9]*) printf '0'; return 0 ;;
    esac
    [ "$component_index" -lt "$(component_count)" ] || component_index=0
    printf '%s' "$component_index"
}

set_current_component_index() {
    local component_index="$1"
    case "$component_index" in
        ''|*[!0-9]*) component_index=0 ;;
    esac
    PB_COMPONENT_INDEX="$component_index"
    pb_set pb_current_component_index "$component_index"
    # The payload selection is one number for the document, not one per
    # component, and selected_payload_index only bounds-checks it. Row 2 of the
    # component being left is a perfectly valid row 2 of the component being
    # entered, so without this the inspector opens on an unrelated entry and the
    # next keystroke edits it.
    set_selected_payload_index ""
}

# Resolve the persisted selection into PB_COMPONENT_INDEX for this handler.
# Called once at the top of the handlers that read or write component fields,
# never per accessor.
load_current_component_index() {
    PB_COMPONENT_INDEX="$(stored_component_index)"
    return 0
}

# --- Adding, removing and reordering ------------------------------------------
# Both frontends go through these. The agent CLI had its own copies of the first
# two before the window could do any of it, and two frontends that disagree
# about what a new component is - or about which identifiers they refuse - hand
# each other documents the other one will not build.

# Reduce an identifier to the token that reaches a file name and a choice id.
# Lives here rather than beside its two callers in lib.packagebuilder.build.sh
# because component_identifier_conflict needs it and the window handlers that
# add a component do not source the build pipeline.
sanitize_component_token() {
    printf '%s' "$1" | /usr/bin/tr -c 'A-Za-z0-9' '_'
}

# Print a sentence naming the component a proposed identifier collides with, or
# nothing when it collides with none.
#
# Two ways to collide, and the second is the one nobody catches by reading: two
# identifiers that differ only in punctuation reduce to one Distribution choice
# id AND one component package file name, so one component quietly replaces the
# other and the product ships without it.
# Arguments: proposed identifier, optional index to exempt (the one being renamed)
component_identifier_conflict() {
    local identifier="$1" skip_index="$2"
    local total="$(component_count)"
    local index=0
    # Set once per iteration.
    local existing
    while [ "$index" -lt "$total" ]; do
        if [ "$index" = "$skip_index" ]; then
            index=$((index + 1))
            continue
        fi
        existing="$(component_get IDENTIFIER "$index")"
        if [ "$existing" = "$identifier" ]; then
            printf 'component %s already has the identifier "%s"' \
                "$((index + 1))" "$identifier"
            return 0
        fi
        if [ "$(sanitize_component_token "$existing")" = "$(sanitize_component_token "$identifier")" ]; then
            printf '"%s" differs from component %s only in punctuation - they would share one choice and overwrite one another in the component directory' \
                "$identifier" "$((index + 1))"
            return 0
        fi
        index=$((index + 1))
    done
    return 0
}

# Print the identifier a component added through the window starts with.
#
# Empty would be simpler, and it is what a new payload entry does with its
# destination. It is the wrong answer here: a second component with no
# identifier collides with the first one that has none, and nothing says so
# until a build refuses the document. What this returns is unique by
# construction and is meant to be typed over.
# Arguments: the index the new component will have
default_component_identifier() {
    local new_index="$1"
    local base="$(component_get IDENTIFIER 0)"
    case "$base" in
        *.*) base="${base%.*}" ;;
        *)   base="com.example.pkg" ;;
    esac
    local suffix=$((new_index + 1))
    local candidate="$base.component$suffix"
    while [ -n "$(component_identifier_conflict "$candidate")" ]; do
        suffix=$((suffix + 1))
        candidate="$base.component$suffix"
    done
    printf '%s' "$candidate"
}

# Append a component and print its index. Prints nothing and returns non-zero
# when the document could not be written.
# Arguments: identifier, optional install location
component_append() {
    local identifier="$1" install_location="$2"
    # model_count, not component_count: the append index has to be the real
    # length of the array, and component_count answers 1 for an empty one.
    local new_index="$(model_count /COMPONENTS)"
    # The whole mutation is silenced, because this function's own output is the
    # index and both callers read it through a command substitution. Anything a
    # tool printed on its way through - plister prints nothing today, which is
    # not a guarantee anybody made - would be read back as part of the number.
    # Failure still travels: the tests below are on exit status, not on output.
    {
        "$plister" append dict "$(model_file)" /COMPONENTS || return 1
        # Past the append there is an empty dict in the array, so a failure from
        # here on has to take it back out. Left behind it is invisible - the
        # caller reports the failure and does not repopulate, so the list never
        # shows it - and the next ordinary edit marks the document dirty and
        # saves it, where model_normalize scaffolds it into a real component
        # with an empty identifier.
        if ! model_set "/COMPONENTS/$new_index/IDENTIFIER" "$identifier"; then
            component_remove_at "$new_index"
            return 1
        fi
        if [ -n "$install_location" ]; then
            if ! model_set "/COMPONENTS/$new_index/INSTALL_LOCATION" "$install_location"; then
                component_remove_at "$new_index"
                return 1
            fi
        fi
        # Fills in every key the new component does not have yet, its empty
        # PAYLOAD array included, so what lands is a component the schema accepts.
        model_normalize
    } >/dev/null
    printf '%s' "$new_index"
    return 0
}

component_remove_at() {
    local component_index="$1"
    "$plister" remove "$(model_file)" "/COMPONENTS/$component_index"
}

# Exchange two components, payload and all.
#
# Not the field-by-field exchange payload_swap does: a component holds a nested
# PAYLOAD array of its own, and swapping two arrays of different lengths element
# by element is a great deal of work to arrive somewhere plister already goes.
# "copy" moves a whole subtree between files, so the crossing is done with four
# subtree copies through a scratch document.
#
# The ORDER of those four is the whole of the safety here, and the obvious order
# is the unsafe one. Copying each component out and then writing the two back
# crossed over touches the model twice: a failure between the two writes leaves
# one component at BOTH indices and the other one only in the scratch file -
# duplicate plus loss, not a half-swap, and the window goes on showing the old
# order over it. So the whole array is copied out instead, crossed over inside
# the scratch document while the model is still untouched, and written back in
# ONE call. plister writes a file atomically, so every failure before that last
# call leaves the model exactly as it was, and the last call either lands whole
# or not at all. Same four copies, no window.
# Arguments: index a, index b
component_swap() {
    local first_index="$1" second_index="$2"
    local model="$(model_file)"
    local scratch="$(state_dir)/component_swap.json"
    /bin/rm -f "$scratch"
    "$plister" set dict "$scratch" / || return 1
    "$plister" insert COMPONENTS copy "$model" /COMPONENTS "$scratch" / || return 1
    # Crossed over inside the scratch: the source of each is the model, which
    # still holds both in their original places.
    "$plister" set copy "$model" "/COMPONENTS/$second_index" "$scratch" "/COMPONENTS/$first_index" || return 1
    "$plister" set copy "$model" "/COMPONENTS/$first_index" "$scratch" "/COMPONENTS/$second_index" || return 1
    "$plister" set copy "$scratch" /COMPONENTS "$model" /COMPONENTS || return 1
    /bin/rm -f "$scratch"
    return 0
}

# --- The component list in the window -----------------------------------------
# Same shape as the payload table above it: rows carry a hidden index column,
# every edit that changes the shape of the list goes through repopulate_components,
# and the buttons under the list are set from the selection.

# Two visible columns plus a hidden third carrying the component's index.
# The item count is there because it is the one thing about a component that
# says at a glance whether it is the one being worked on, and because a
# component with no payload builds an empty package without complaining.
populate_component_table() {
    local total="$(component_count)"
    local index=0
    # Set once per iteration.
    local title items
    {
        while [ "$index" -lt "$total" ]; do
            title="$(table_cell "$(component_title "$index")")"
            # A component of a document with nothing filled in yet has no title,
            # no identifier and no project name to fall back to, and a blank row
            # is not something a person can click on with any confidence. This
            # placeholder is display only: component_title is what reaches the
            # Distribution, and an unnamed choice there is the build's business.
            [ -n "$title" ] || title="Component $((index + 1))"
            items="$(payload_count "$index")"
            printf '%s\t%s\t%s\n' "$title" "$items" "$index"
            index=$((index + 1))
        done
    } | "$dialog_tool" "$document_uuid" "$COMPONENT_TABLE_ID" omc_table_set_rows_from_stdin
}

select_component_row() {
    local component_index="$1"
    "$dialog_tool" "$document_uuid" "$COMPONENT_TABLE_ID" omc_select_row "$component_index"
}

# Enable the strip buttons that make sense for the current selection. Unlike the
# payload strip there is no "nothing selected" state: a document always has at
# least one component and one of them is always current.
refresh_component_buttons() {
    local total="$(component_count)"
    # A project needs a component, so the last one cannot be removed.
    if [ "$total" -gt 1 ]; then
        enable_view "$COMPONENT_REMOVE_ID" 1
    else
        enable_view "$COMPONENT_REMOVE_ID" 0
    fi
    if [ "$PB_COMPONENT_INDEX" -gt 0 ]; then
        enable_view "$COMPONENT_UP_ID" 1
    else
        enable_view "$COMPONENT_UP_ID" 0
    fi
    if [ "$PB_COMPONENT_INDEX" -lt "$((total - 1))" ]; then
        enable_view "$COMPONENT_DOWN_ID" 1
    else
        enable_view "$COMPONENT_DOWN_ID" 0
    fi
    return 0
}

# Write the current component into the Component tab. Guarded by the loading
# flag for the reason push_payload_item_to_window is: ten programmatic writes
# that field.changed would otherwise read as ten edits. The previous flag is
# restored rather than cleared, because this also runs inside
# push_model_to_window's own guarded stretch.
push_component_to_window() {
    local previous_flag="$(pb_get pb_loading)"
    pb_set pb_loading "$(/bin/date '+%s')"
    set_value "$COMPONENT_TITLE_ID" "$(component_get TITLE)"
    set_value "$IDENTIFIER_ID" "$(component_get IDENTIFIER)"
    set_value "$INSTALL_LOCATION_ID" "$(component_get INSTALL_LOCATION)"
    set_value "$AUTH_ID" "$(component_get AUTH)"
    set_value "$COMPONENT_DESCRIPTION_ID" "$(component_get DESCRIPTION)"
    set_value "$OVERWRITE_ID" "$(component_get_bool_str OVERWRITE_PERMISSIONS)"
    set_value "$RELOCATABLE_ID" "$(component_get_bool_str RELOCATABLE)"
    set_value "$COMPONENT_SELECTED_ID" "$(component_get_bool_str SELECTED)"
    set_value "$PREINSTALL_ID" "$(component_get PREINSTALL)"
    set_value "$POSTINSTALL_ID" "$(component_get POSTINSTALL)"
    set_value "$ADD_TO_PATH_ID" "$(component_get ADD_TO_PATH)"
    set_value "$COMPONENT_VERSION_ID" "$(component_get VERSION)"
    set_value "$COMPONENT_VERSION_HINT_ID" "$(component_version_hint)"
    set_value "$COMPONENT_CHOICE_NOTE_ID" "$(choice_list_note)"
    # Opened when it is hiding something, closed when it is not. A disclosure
    # that quietly holds a preinstall script is worse than no disclosure.
    set_state "$COMPONENT_OPTIONS_ID" isExpanded "$(bool_str "$(component_has_options)")"
    pb_set pb_loading "$previous_flag"
    return 0
}

# What to show beside the version field, which is empty for a component that
# takes the project's.
#
# Inheritance is the common case and an empty field says nothing about it. For a
# version that matters more than for a title: this is the number macOS records
# in its receipt database, and "empty" reads as "none" rather than as "2.4".
component_version_hint() {
    # A component that states its own version has it on screen already.
    [ -z "$(component_get VERSION)" ] || return 0
    local project_version="$(model_get /PROJECT/VERSION)"
    [ -n "$project_version" ] || return 0
    printf 'project: %s' "$project_version"
}

# Put the version caption back in step with the model.
#
# Called from everywhere either half of the answer can change: the component's
# own field, the project's field, and the two paths that fill the project
# version in from an artifact. A caption that is only refreshed when a component
# is selected is worse than no caption, because it goes on naming a version that
# is no longer the one this component would inherit.
refresh_version_hint() {
    set_value "$COMPONENT_VERSION_HINT_ID" "$(component_version_hint)"
    return 0
}

# Why the two installer-choice controls have no effect, when they have none.
#
# TITLE, DESCRIPTION and SELECTED only ever reach a <choice> the user can see,
# and "never" is the default. Saying so is better than either hiding the
# controls - which leaves a user who sets CUSTOMIZE later wondering where they
# went - or letting them look like they do something.
choice_list_note() {
    [ "$(model_get /DISTRIBUTION/CUSTOMIZE)" = "never" ] || return 0
    printf 'Customize is Never on the Distribution tab, so the installer shows no choice list and these have no effect.'
}

# Succeed when the disclosure is hiding a value somebody chose, so it can be
# opened rather than quietly holding it.
component_has_options() {
    [ "$(component_get_bool OVERWRITE_PERMISSIONS)" = "0" ] || { printf '1'; return 0; }
    [ "$(component_get_bool RELOCATABLE)" = "0" ] || { printf '1'; return 0; }
    [ -z "$(component_get PREINSTALL)" ] || { printf '1'; return 0; }
    [ -z "$(component_get POSTINSTALL)" ] || { printf '1'; return 0; }
    [ -z "$(component_get ADD_TO_PATH)" ] || { printf '1'; return 0; }
    [ -z "$(component_get DESCRIPTION)" ] || { printf '1'; return 0; }
    # SELECTED defaults to on, so off is the choice worth revealing.
    [ "$(component_get_bool SELECTED)" = "1" ] || { printf '1'; return 0; }
    printf '0'
}

# Adopt a component: record it, show its fields, refill the payload table from
# it, and set the strip buttons. Arguments: component index
show_component_selection() {
    local component_index="$1"
    set_current_component_index "$component_index"
    push_component_to_window
    # The payload table belongs to the component, so it is rebuilt here rather
    # than left showing the rows of the one just left.
    if [ "$(payload_count)" -gt 0 ]; then
        repopulate_payload 0
    else
        repopulate_payload ""
    fi
    refresh_component_buttons
    return 0
}

# Rebuild the list in place, keeping the selection where it is. For the edits
# that change what a row *shows* - a title, the identifier a title falls back
# to, a payload count - rather than which components there are.
#
# Called from repopulate_payload rather than from the eight handlers that add or
# remove payload entries, for the same reason the component index is resolved in
# one place: a handler that forgets leaves a stale count on screen, and nothing
# about the window says which handler forgot. Re-selecting the row the selection
# is already on is what makes that safe - see PackageBuilder.component.select.sh.
refresh_component_list() {
    populate_component_table
    select_component_row "$PB_COMPONENT_INDEX"
    return 0
}

# Rebuild the list and put the selection on a chosen component. Every edit that
# changes the shape of the list goes through here, for the reason
# repopulate_payload exists: setting a table's rows replaces them and does not
# move the selection. Arguments: index to select, or "" for the first
repopulate_components() {
    local wanted_index="$1"
    local total="$(component_count)"
    # The rows are written here and again further down, because
    # show_component_selection refills the payload and repopulate_payload counts
    # the rows for the list. Writing them once would mean either selecting a row
    # before it exists - which the engine reads as an out-of-range clear - or
    # taking the payload out of the one funnel every shape change goes through.
    # The duplicate is a handful of process spawns on a button press.
    populate_component_table
    case "$wanted_index" in
        ''|*[!0-9]*) wanted_index=0 ;;
    esac
    [ "$wanted_index" -lt "$total" ] || wanted_index=0
    # Recorded before the row is selected, not after. Selecting a row can echo
    # back as a selection event, and an echo that arrives while the stored index
    # is still the old one misses component.select's already-current exit and
    # runs a second, concurrent adoption of the same component. It converges,
    # but it costs nothing to make the echo inert on arrival.
    set_current_component_index "$wanted_index"
    select_component_row "$wanted_index"
    show_component_selection "$wanted_index"
    return 0
}

# ==============================================================================
# Payload
# ==============================================================================

payload_count() {
    local component_index="$1"
    [ -n "$component_index" ] || component_index="$PB_COMPONENT_INDEX"
    model_count "/COMPONENTS/$component_index/PAYLOAD"
}

# Print the model key path of one field of one payload entry.
# Arguments: index, field (may itself contain a slash, e.g. VERIFY/SIGNED_BY),
# optional component index
payload_key() {
    local entry_index="$1" field="$2" component_index="$3"
    [ -n "$component_index" ] || component_index="$PB_COMPONENT_INDEX"
    printf '/COMPONENTS/%s/PAYLOAD/%s/%s' "$component_index" "$entry_index" "$field"
}

payload_get() {
    local entry_index="$1" field="$2" component_index="$3"
    model_get "$(payload_key "$entry_index" "$field" "$component_index")"
}

payload_set() {
    local entry_index="$1" field="$2" new_value="$3" component_index="$4"
    model_set "$(payload_key "$entry_index" "$field" "$component_index")" "$new_value"
}

# --- Selection ----------------------------------------------------------------
# Which row the inspector is showing, as an index into the current component's
# PAYLOAD.
# Prints nothing when there is no selection. The stored value is re-checked
# against the current count on every read: a remove or an external reload can
# shrink the array under a selection that was valid when it was made, and every
# caller would otherwise address a payload entry that no longer exists.
selected_payload_index() {
    local entry_index="$(pb_get pb_selected_payload_index)"
    case "$entry_index" in
        ''|*[!0-9]*) return 0 ;;
    esac
    local entry_count="$(payload_count)"
    [ "$entry_index" -lt "$entry_count" ] || return 0
    printf '%s' "$entry_index"
}

set_selected_payload_index() {
    local entry_index="$1"
    pb_set pb_selected_payload_index "$entry_index"
}

# Select a row in the table. omc_select_row takes a 0-based row index, which is
# the one place in this API where the base differs from a Picker's 1-based
# option index - and the two appear a few lines apart in this file. Rows are
# written in model order, so the row index and the payload index are the same
# number; this helper is the only place that relies on that.
# Arguments: payload index
select_payload_row() {
    local entry_index="$1"
    "$dialog_tool" "$document_uuid" "$PAYLOAD_TABLE_ID" omc_select_row "$entry_index"
}

deselect_payload_row() {
    "$dialog_tool" "$document_uuid" "$PAYLOAD_TABLE_ID" omc_deselect
}

# --- Paths --------------------------------------------------------------------
# Absolute directory containing the document, or nothing when it is unsaved.
document_dir() {
    local p="$(doc_path)"
    [ -n "$p" ] || return 0
    /usr/bin/dirname "$p"
}

# Replace every occurrence of a literal needle in a string.
#
# Not sed. Substitution here is textual and a bad value corrupts output silently
# rather than loudly: "&" in a sed replacement means "the matched text", which is
# how makepkg.sh once produced a readme reading "replay 2__VERSION__2" and exited
# 0. Parameter expansion has no such metacharacters.
# Arguments: haystack, needle, replacement
str_replace() {
    local haystack="$1" needle="$2" replacement="$3"
    local result=""
    # Set only in the matching branch of the loop below.
    local head
    [ -n "$needle" ] || { printf '%s' "$haystack"; return 0; }
    while [ -n "$haystack" ]; do
        case "$haystack" in
            *"$needle"*)
                head="${haystack%%"$needle"*}"
                result="$result$head$replacement"
                haystack="${haystack#*"$needle"}"
                ;;
            *)
                result="$result$haystack"
                haystack=""
                ;;
        esac
    done
    printf '%s' "$result"
}

# Expand every token except ${ARTIFACTS_DIR}. Kept separate because resolving
# ARTIFACTS_DIR itself runs through an expansion, and a single function would
# recurse forever on a document whose ARTIFACTS_DIR contains the token.
expand_basic_tokens() {
    local text="$1"
    case "$text" in
        *'${'*) ;;
        *) printf '%s' "$text"; return 0 ;;
    esac
    text="$(str_replace "$text" '${NAME}' "$(model_get /PROJECT/NAME)")"
    text="$(str_replace "$text" '${VERSION}' "$(model_get /PROJECT/VERSION)")"
    # ${DATE} is fixed once per build; outside a build it is today.
    text="$(str_replace "$text" '${DATE}' "${PB_BUILD_DATE:-$(/bin/date '+%Y-%m-%d')}")"
    text="$(str_replace "$text" '${PROJECT_DIR}' "$(document_dir)")"
    printf '%s' "$text"
}

# Make a path absolute: absolute stays, ~ expands, anything else is relative to
# the directory containing the document. A relative path in an
# unsaved document has no base to resolve against and is returned unchanged, so
# callers see a path that does not exist rather than one resolved against the
# working directory OMC happened to hand the handler.
absolutize() {
    local path="$1" base_dir="$2"
    case "$path" in
        '') return 0 ;;
        /*) printf '%s' "$path" ;;
        '~') printf '%s' "$HOME" ;;
        '~/'*) printf '%s%s' "$HOME" "${path#\~}" ;;
        *)
            if [ -n "$base_dir" ]; then
                printf '%s/%s' "$base_dir" "$path"
            else
                printf '%s' "$path"
            fi
            ;;
    esac
}

# Absolute PROJECT.ARTIFACTS_DIR, or nothing when it is unset. Optional by
# design: a document may use absolute or document-relative sources and
# never set it.
artifacts_dir_abs() {
    local raw="$(model_get /PROJECT/ARTIFACTS_DIR)"
    [ -n "$raw" ] || return 0
    local expanded="$(expand_basic_tokens "$raw")"
    [ -n "$expanded" ] || return 0
    absolutize "$expanded" "$(document_dir)"
}

# Succeed when a stored value uses ${ARTIFACTS_DIR} and there is no artifacts
# folder to resolve it against.
#
# This is the case that counts as a precondition failure rather than a silent
# empty string, and the reason is worth keeping in view: a source stored as
# ${ARTIFACTS_DIR}/usr/local/bin/replay collapses to /usr/local/bin/replay,
# which very likely *exists* - it is the previously installed copy. Reading a
# version from it would report the version of the last release and call it the
# new one, which is precisely the stale-artifact mistake the whole verify stage
# exists to catch. Found in review, 2026-08-06.
uses_unset_artifacts_dir() {
    local raw="$1"
    case "$raw" in
        *'${ARTIFACTS_DIR}'*) ;;
        *) return 1 ;;
    esac
    [ -z "$(artifacts_dir_abs)" ]
}

# Expand all five placeholders. Purely textual: callers that must
# not accept an empty ${ARTIFACTS_DIR} ask uses_unset_artifacts_dir first, so
# this stays usable for the name and destination fields, where the token is not
# expected in the first place.
expand_tokens() {
    local raw_text="$1"
    local text="$(expand_basic_tokens "$raw_text")"
    case "$text" in
        *'${ARTIFACTS_DIR}'*)
            text="$(str_replace "$text" '${ARTIFACTS_DIR}' "$(artifacts_dir_abs)")"
            ;;
    esac
    printf '%s' "$text"
}

# Turn a stored path into the absolute path it names on this machine. Prints
# nothing and returns non-zero when the value names an artifacts folder that is
# not set, so a caller cannot mistake the collapsed path for a real one.
resolve_stored_path() {
    local stored="$1"
    [ -n "$stored" ] || return 1
    if uses_unset_artifacts_dir "$stored"; then
        return 1
    fi
    local expanded="$(expand_tokens "$stored")"
    [ -n "$expanded" ] || return 1
    absolutize "$expanded" "$(document_dir)"
}

# Succeed when a path contains a ".." component. Wrapping both ends in slashes
# makes one pattern cover the bare, leading, interior and trailing cases at
# once, and keeps a name that merely starts with dots - "..config" - out of it.
path_has_dotdot() {
    case "/$1/" in
        */../*) return 0 ;;
    esac
    return 1
}

# Print a path with runs of slashes collapsed and "." components dropped, so
# that two spellings of one path compare equal.
#
# This exists because every gate on a destination is a literal string
# comparison, and a literal comparison is only as good as the spelling it is
# given: "/opt/a/./b" and "/opt/a//b" both name a path under "/opt/a" while
# matching no prefix test for it. Refusing those two spellings by name was the
# first instinct and it is wrong - the next spelling reopens it. Normalizing
# once, at the boundary, is what actually closes the class.
#
# ".." is deliberately NOT resolved here. Resolving it lexically is incorrect
# wherever a symlink is involved, so path_has_dotdot refuses it outright rather
# than this function pretending to fix it.
normalize_path() {
    local path="$1"
    # Set by the loop below.
    local component
    local leading="" remainder="$path" result=""
    case "$path" in
        /*) leading="/" ;;
    esac
    while [ -n "$remainder" ]; do
        component="${remainder%%/*}"
        case "$remainder" in
            */*) remainder="${remainder#*/}" ;;
            *) remainder="" ;;
        esac
        # An empty component is a doubled slash; "." names where it already is.
        case "$component" in
            ''|.) continue ;;
        esac
        result="$result/$component"
    done
    if [ -z "$result" ]; then
        # Nothing but slashes and dots: the root, or here.
        printf '%s' "${leading:-.}"
        return 0
    fi
    if [ -n "$leading" ]; then
        printf '%s' "$result"
    else
        printf '%s' "${result#/}"
    fi
}

# Succeed when child is at or below parent. Both are compared literally: the
# case patterns interpolate parent, so a parent containing a glob character
# would otherwise match more than itself.
#
# A child carrying ".." is refused outright rather than compared. A literal
# prefix test says nothing true about an unnormalized path - "/usr/local/../.."
# passes any prefix test for "/usr/local" while naming the root - so answering
# it at all would be answering the wrong question. Callers that want a precise
# complaint should test path_has_dotdot first; this is the backstop for the
# ones that do not.
path_is_under() {
    local child="$1" parent="$2"
    [ -n "$parent" ] || return 1
    path_has_dotdot "$child" && return 1
    # The root is the parent of every absolute path, and it has to be handled
    # before the trailing slash is stripped - "/" would otherwise become the
    # empty string, which is the parent of nothing. The default install
    # location is "/", so this is the common case rather than the exotic one.
    if [ "$parent" = "/" ]; then
        case "$child" in
            /*) return 0 ;;
        esac
        return 1
    fi
    parent="${parent%/}"
    case "$child" in
        "$parent") return 0 ;;
        "$parent"/*) return 0 ;;
    esac
    return 1
}

# --- Who the package installs for (DISTRIBUTION/DOMAIN) ----------------------
# "system" installs onto the Mac's disk, as every package did before the key
# existed; "user" installs into the home folder of whoever runs the installer,
# with no administrator password. Anything else - absent, empty, misspelled -
# reads as "system" here, and check_distribution_preconditions refuses a value
# that is present and wrong rather than letting a typo quietly build a
# system-wide package.
install_domain() {
    case "$(model_get /DISTRIBUTION/DOMAIN)" in
        user) printf 'user' ;;
        *) printf 'system' ;;
    esac
}

# The install location a component has when it does not state one: the root of
# the volume, or the home folder.
domain_root() {
    if [ "$(install_domain)" = "user" ]; then
        printf '~'
    else
        printf '/'
    fi
}

# Print a path on the target in the form pkgbuild and every check below works
# in. A per-user package writes its paths "~/..." in the document, so they
# cannot be mistaken for system paths; Installer takes a per-user package's
# install location relative to the home folder, so "~" becomes "/" and "~/x"
# becomes "/x". Everything else is printed unchanged, including a "~" path in
# a system package - domain_path_problem is what refuses that, by name.
#
# Only the leading "~" is touched, so a path still carrying a token such as
# ${VERSION} converts the same way before or after expansion.
target_path() {
    local path="$1"
    if [ "$(install_domain)" = "user" ]; then
        case "$path" in
            '~') printf '/'; return 0 ;;
            '~/'*) printf '%s' "${path#\~}"; return 0 ;;
        esac
    fi
    printf '%s' "$path"
}

# The inverse, for messages: a path in target_path's form, spelled the way the
# document spells it. A per-user package's "/.local/bin" is shown as
# "~/.local/bin", because that is what the reader has to go and find.
shown_target_path() {
    local path="$1"
    if [ "$(install_domain)" = "user" ]; then
        case "$path" in
            /) printf '~'; return 0 ;;
            /*) printf '~%s' "$path"; return 0 ;;
        esac
    fi
    printf '%s' "$path"
}

# Print why a destination or install location, as the document writes it
# (tokens expanded), does not fit who the package installs for. Prints nothing
# when it fits. Arguments: the path, and what to call it in the message.
#
# The two spellings are kept apart on purpose. A "~/" path in a system package
# would stage as a folder literally named "~" under the root, and a "/" path in
# a per-user package would land inside the home folder under a system-looking
# name - both install somewhere nobody meant, and neither fails on its own.
domain_path_problem() {
    local path="$1" what="$2"
    if [ "$(install_domain)" = "user" ]; then
        case "$path" in
            '~'|'~/'*) return 0 ;;
        esac
        printf '%s "%s" must start with ~/ - this package installs for the user, into their home folder' "$what" "$path"
        return 0
    fi
    case "$path" in
        '~'|'~/'*)
            printf '%s "%s" is in a home folder, which only a package that installs for the user can install into - set Installs for to the user, or use an absolute path' "$what" "$path"
            return 0
            ;;
        /*) return 0 ;;
    esac
    printf '%s "%s" must be an absolute path' "$what" "$path"
}

# A component's install location in target_path's form, with the domain's root
# standing in for an empty one. Tokens are expanded, so a location such as
# "~/.local/share/tool/versions/${VERSION}" follows the version like the
# destinations under it do.
# Arguments: optional component index, defaulting to the current one
component_install_location() {
    local location="$(expand_tokens "$(component_get INSTALL_LOCATION "$1")")"
    [ -n "$location" ] || location="$(domain_root)"
    target_path "$location"
}

# Bring every component in line with a domain that was just chosen: an install
# location still at the other domain's root moves to this one's, and an AUTH
# still at the other domain's default moves to this one's. Anything a component
# states beyond those defaults is left for the preconditions to judge, because
# guessing where "/usr/local/bin/tool" belongs in a home folder is not this
# function's call to make. Destinations are not touched for the same reason.
# Returns non-zero when a write failed. Arguments: the new domain
apply_domain_defaults() {
    local domain="$1"
    local total="$(component_count)"
    local component_index=0
    # Set by the loop below.
    local location auth
    while [ "$component_index" -lt "$total" ]; do
        location="$(component_get INSTALL_LOCATION "$component_index")"
        auth="$(component_get AUTH "$component_index")"
        if [ "$domain" = "user" ]; then
            case "$location" in
                ''|/) component_set INSTALL_LOCATION '~' "$component_index" || return 1 ;;
            esac
            [ "$auth" != "Root" ] || component_set AUTH User "$component_index" || return 1
        else
            case "$location" in
                '~'|'~/') component_set INSTALL_LOCATION / "$component_index" || return 1 ;;
            esac
            [ "$auth" != "User" ] || component_set AUTH Root "$component_index" || return 1
        fi
        component_index=$((component_index + 1))
    done
    return 0
}

# How many payload destinations, across every component, do not fit the
# document's domain. Used to warn when the domain changes under a payload that
# was written for the other one.
count_domain_mismatches() {
    local total="$(component_count)"
    local mismatches=0 component_index=0
    # Set by the loops below.
    local entry_count index destination
    while [ "$component_index" -lt "$total" ]; do
        entry_count="$(payload_count "$component_index")"
        index=0
        while [ "$index" -lt "$entry_count" ]; do
            destination="$(expand_tokens "$(payload_get "$index" DESTINATION "$component_index")")"
            if [ -n "$destination" ] && [ -n "$(domain_path_problem "$destination" x)" ]; then
                mismatches=$((mismatches + 1))
            fi
            index=$((index + 1))
        done
        component_index=$((component_index + 1))
    done
    printf '%s' "$mismatches"
}

# --- Components that only run scripts, and Add to PATH -----------------------
# Succeed when a component has something for Installer to run: a preinstall or
# postinstall script of its own, or a folder to add to the PATH, for which the
# build writes the postinstall. Such a component may have an empty payload and
# is then built with pkgbuild --nopayload.
# Arguments: optional component index, defaulting to the current one
component_has_scripts() {
    local component_index="$1"
    [ -n "$(component_get PREINSTALL "$component_index")" ] && return 0
    [ -n "$(component_get POSTINSTALL "$component_index")" ] && return 0
    [ -n "$(component_get ADD_TO_PATH "$component_index")" ] && return 0
    return 1
}

# The folder of an ADD_TO_PATH value relative to the home folder, as
# pb_add_to_path.sh takes it: "~/.local/bin" gives ".local/bin".
# Arguments: the value
add_to_path_folder() {
    local folder="${1#\~/}"
    printf '%s' "${folder%/}"
}

# Print why a component's ADD_TO_PATH cannot be built, or nothing when it can
# (or is empty). One reason, the first that applies.
#
# The value lands in a shell startup file that runs in every Terminal window the
# user opens, so it is held to a character set that cannot carry shell syntax
# rather than quoted and hoped for. pb_add_to_path.sh applies the same set.
#
# The install location has to be the home folder itself because of how the
# postinstall learns which home folder that is: from $2, which Installer sets to
# where it put the component - the home folder for a component installed at
# "~", and somewhere below it otherwise.
# Arguments: optional component index, defaulting to the current one
add_to_path_problem() {
    local component_index="$1"
    local value="$(component_get ADD_TO_PATH "$component_index")"
    [ -n "$value" ] || return 0
    if [ "$(install_domain)" != "user" ]; then
        printf 'Add to PATH needs a package that installs for the user - set Installs for to the user who runs it'
        return 0
    fi
    local folder="$(add_to_path_folder "$value")"
    case "$value" in
        '~/'*) ;;
        *) folder="" ;;
    esac
    case "$folder" in
        ''|*[!A-Za-z0-9._/-]*) folder="" ;;
    esac
    case "/$folder/" in
        */../*|*/./*|*//*) folder="" ;;
    esac
    if [ -z "$folder" ]; then
        printf 'Add to PATH "%s" must be a folder in the home folder, written ~/ and then letters, digits, dot, underscore, hyphen and slash, such as ~/.local/bin' "$value"
        return 0
    fi
    if [ -n "$(component_get POSTINSTALL "$component_index")" ]; then
        printf 'Add to PATH writes this component'\''s postinstall script, so the component cannot also have one - give Add to PATH a component of its own'
        return 0
    fi
    local location="$(expand_tokens "$(component_get INSTALL_LOCATION "$component_index")")"
    case "$location" in
        ''|'~'|'~/') ;;
        *)
            printf 'Add to PATH needs the component'\''s install location to be ~, the home folder itself - give it a component of its own'
            return 0
            ;;
    esac
    return 0
}

# Succeed when a payload source is itself a symbolic link.
#
# A package cannot carry such a source as a link. Every add path runs the
# source through canonical_path, which stores what the link points to, and ditto
# follows a link when staging - so a link from usr/local/bin into libexec
# shipped as a second copy of the binary, with nothing said. A link whose
# target does not exist yet failed later, as "is not there". Either way the
# answer is a postinstall script that makes the link, so the source is refused
# up front with that advice. Found packaging actionui-mcp, 2026-09-24.
#
# Trailing slashes are dropped first: "[ -L link/ ]" follows the link and says
# no. Only the last component is asked about - a link higher up the path, such
# as an artifacts folder that is itself a link, is ordinary and fine, and so are
# the links inside a bundle, which ditto copies as links.
is_symlink_source() {
    local path="$1"
    while :; do
        case "$path" in
            */) [ "$path" != "/" ] || break; path="${path%/}" ;;
            *) break ;;
        esac
    done
    [ -n "$path" ] && [ -L "$path" ]
}

# The advice that goes with refusing a symlink source, for the CLI and the log.
symlink_source_advice() {
    local path="$1"
    local target="$(canonical_path "$path")"
    if [ -n "$target" ]; then
        printf '%s is a symbolic link. A package carries a copy of what a link points to, not the link: add %s to ship that file, or make the link in a postinstall script' "$path" "$target"
    else
        printf '%s is a symbolic link to something that is not there. A package cannot carry the link itself: make it in a postinstall script' "$path"
    fi
}

# Canonicalize a path, or print it unchanged when it cannot be resolved (it
# does not exist yet, or a component is unreadable).
canonical_or_self() {
    local path="$1"
    [ -n "$path" ] || return 0
    local canonical="$(canonical_path "$path")"
    if [ -n "$canonical" ]; then printf '%s' "$canonical"; else printf '%s' "$path"; fi
}

# Print a path relative to a directory when it is at or below it, and return
# non-zero when it is not.
#
# Both sides are canonicalized first, and that is load-bearing rather than
# tidiness: an artifact path has been through canonical_path while the document
# path is whatever the open panel handed over, and on macOS that is exactly the
# difference between /var/folders/... and /private/var/folders/... - one
# directory under two names, which a literal prefix test calls unrelated. The
# symptom would be a source stored as an absolute path in a project that sits
# right next to it, so the project would stop being portable with no message.
relative_to() {
    local path="$1" base_dir="$2"
    local canonical_path_value="$(canonical_or_self "$path")"
    local canonical_base="$(canonical_or_self "$base_dir")"
    [ -n "$canonical_path_value" ] || return 1
    [ -n "$canonical_base" ] || return 1
    path_is_under "$canonical_path_value" "$canonical_base" || return 1
    local relative="${canonical_path_value#"${canonical_base%/}"}"
    relative="${relative#/}"
    [ -n "$relative" ] || return 1
    printf '%s' "$relative"
    return 0
}

# Turn an absolute path into the form a non-payload field should store: relative
# to the document's folder when it is below it, else absolute.
#
# ${ARTIFACTS_DIR} is deliberately not consulted. That folder holds build
# products; a readme, a license or an install script is part of the project and
# lives with it, so writing one as ${ARTIFACTS_DIR}-relative would tie a file
# that never moves to the one field that changes every release.
store_document_relative_path() {
    local absolute_path="$1"
    local relative
    [ -n "$absolute_path" ] || return 0
    relative="$(relative_to "$absolute_path" "$(document_dir)")" && {
        printf '%s' "$relative"
        return 0
    }
    printf '%s' "$absolute_path"
}

# Record a browsed path into the document field a control edits, and echo it
# back into that control. Shared by every Browse button on the Package,
# Distribution and Output tabs, all of which do exactly this.
# Arguments: text field view id, chosen path
store_browsed_path() {
    local view_id="$1" chosen="$2"
    [ -n "$chosen" ] || return 0
    has_model || return 0

    local key_path="$(field_key_path "$view_id")"
    if [ -z "$key_path" ]; then
        dbg "store_browsed_path: view $view_id is not in the field map"
        return 0
    fi

    if ! model_lock; then
        set_status "Busy - that path was not recorded, please try again"
        return 0
    fi

    local stored="$(store_document_relative_path "$(canonical_or_self "$chosen")")"
    if [ "$stored" = "$(model_get "$key_path")" ]; then
        model_unlock
        return 0
    fi
    if ! model_set "$key_path" "$stored"; then
        model_unlock
        set_status "Could not record that path"
        return 0
    fi

    mark_dirty
    # The echo back into the control is a programmatic write like any other.
    local previous_flag="$(pb_get pb_loading)"
    pb_set pb_loading "$(/bin/date '+%s')"
    set_value "$view_id" "$stored"
    pb_set pb_loading "$previous_flag"
    model_unlock
    return 0
}

# Turn an absolute path into the form the document should store: relative to
# ${ARTIFACTS_DIR} when it is below it, else relative to the document's folder
# when it is below that, else absolute.
store_path() {
    local absolute_path="$1"
    # Declared apart from its assignments on purpose: "local" is itself a
    # command, so "local relative=$(...)" would make the "&&" below test local's
    # status, which is always 0, and every path would come out absolute.
    local relative
    [ -n "$absolute_path" ] || return 0
    relative="$(relative_to "$absolute_path" "$(artifacts_dir_abs)")" && {
        printf '${ARTIFACTS_DIR}/%s' "$relative"
        return 0
    }
    relative="$(relative_to "$absolute_path" "$(document_dir)")" && {
        printf '%s' "$relative"
        return 0
    }
    printf '%s' "$absolute_path"
}

# --- Looking at an artifact ---------------------------------------------------
# Print the path of a bundle's Info.plist, or nothing when the argument is not a
# bundle.
#
# Two layouts, and the second is the one that bites. An .app, .prefPane,
# .qlgenerator, .mdimporter or .saver keeps its Info.plist under Contents. A
# .framework is a *versioned* bundle and keeps it under Versions/<v>/Resources
# with no Contents directory at all - so a Contents-only test reports that a
# framework is not a bundle, which costs it mode 0755, all four verify toggles,
# and its version read, while the destination guess still works from the
# extension and makes the result look deliberate. Found in review, 2026-08-06.
bundle_info_plist() {
    local bundle_path="$1"
    # Set by the "for" below.
    local candidate
    [ -d "$bundle_path" ] || return 0
    if [ -f "$bundle_path/Contents/Info.plist" ]; then
        printf '%s/Contents/Info.plist' "$bundle_path"
        return 0
    fi
    # Current first, so a framework with several versions answers for the one
    # it actually publishes.
    for candidate in "$bundle_path"/Versions/Current/Resources/Info.plist \
                     "$bundle_path"/Versions/*/Resources/Info.plist \
                     "$bundle_path"/Resources/Info.plist; do
        if [ -f "$candidate" ]; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    return 0
}

is_bundle() {
    local bundle_path="$1"
    [ -n "$(bundle_info_plist "$bundle_path")" ]
}

# Print a bundle's main executable path, or nothing when the argument is not a
# bundle or names an executable that is not there.
bundle_executable() {
    local bundle_path="$1"
    # Set by the "for" below.
    local candidate
    local info_plist="$(bundle_info_plist "$bundle_path")"
    [ -n "$info_plist" ] || return 0
    local executable_name="$("$plister" get value "$info_plist" /CFBundleExecutable 2>/dev/null)"
    if [ -z "$executable_name" ]; then
        executable_name="$(/usr/bin/basename "$bundle_path")"
        executable_name="${executable_name%.*}"
    fi
    # Contents/MacOS for an ordinary bundle; for a framework the executable sits
    # in the version directory beside Resources rather than under a MacOS
    # folder, which is the directory two levels up from the Info.plist.
    local version_dir="$(/usr/bin/dirname "$(/usr/bin/dirname "$info_plist")")"
    for candidate in "$bundle_path/Contents/MacOS/$executable_name" \
                     "$version_dir/$executable_name" \
                     "$bundle_path/$executable_name"; do
        if [ -f "$candidate" ]; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    return 0
}

# Succeed when the path is a Mach-O file. "file -b" is used rather than a magic
# number read because it reports fat binaries and thin ones alike.
is_macho() {
    local path="$1"
    # Declared apart from its assignment: the "|| return 1" has to test "file",
    # and "local description=$(...)" would test local instead.
    local description
    [ -f "$path" ] || return 1
    description="$(/usr/bin/file -b "$path" 2>/dev/null)" || return 1
    case "$description" in
        *Mach-O*) return 0 ;;
    esac
    return 1
}

# Succeed when the path is a Mach-O *image* - something that can be installed
# and run: an executable, a dylib, a loadable bundle. A relocatable object file
# is excluded, and that is the whole point of having this beside is_macho: every
# .o in a build folder is a Mach-O, so a folder scan that used is_macho came
# back with three hundred object files and the three artifacts buried in them.
#
# Only the first line of "file -b" is looked at. A fat file makes it print one
# summary line and then one line per architecture, and those per-architecture
# lines carry the *file name* even under -b - so a universal executable called
# "objectkit" reported "...executable...\nobjectkit (for architecture x86_64):
# ..." and the object test matched its own name. Line one never carries the
# name, for a thin file or a fat one, and it says "object" for a fat object file
# and never for a fat executable. That is the whole question, so line one alone
# answers it.
is_macho_image() {
    local path="$1"
    # Declared apart from its assignment, as in is_macho: the "|| return 1" has
    # to test the pipeline rather than local's own status.
    local summary
    [ -f "$path" ] || return 1
    summary="$(/usr/bin/file -b "$path" 2>/dev/null | /usr/bin/head -n 1)" || return 1
    case "$summary" in
        # "Mach-O object i386", "Mach-O 64-bit object arm64", and inside a fat
        # summary "[arm64:Mach-O 64-bit object arm64]".
        #
        # The space before "object" is all the anchoring this needs, and the
        # first version of this test asked for "-bit object" instead, which was
        # wrong: file emits the "64-bit" token only for MH_MAGIC_64, so every
        # 32-bit object - i386, armv7, arm64_32 - said "Mach-O object i386" and
        # sailed through as an artifact. The one guard this function exists for
        # was off for any build folder holding watchOS or armv7 objects. Found
        # in review, 2026-08-22.
        *Mach-O*\ object*) return 1 ;;
        *Mach-O*) return 0 ;;
    esac
    return 1
}

# Print the executable this payload entry's checks apply to: the file itself for
# a bare binary, the main executable for a bundle, nothing for anything else.
# This is what decides whether the verify toggles start on and what
# a version read runs.
artifact_executable() {
    local artifact_path="$1"
    # Set only on the bundle branch.
    local executable
    if is_bundle "$artifact_path"; then
        executable="$(bundle_executable "$artifact_path")"
        if [ -n "$executable" ] && is_macho "$executable"; then
            printf '%s' "$executable"
        fi
        return 0
    fi
    if is_macho "$artifact_path"; then
        printf '%s' "$artifact_path"
    fi
    return 0
}

# The folder in a home folder that stands for a system folder, for a package
# that installs for the user: ~/Applications for /Applications, ~/.local/bin for
# /usr/local/bin, and ~/Library/... for /Library/.... A system package gets the
# folder back unchanged, and so does a folder with no per-user counterpart,
# which the preconditions then refuse by name.
# Arguments: system folder
domain_directory() {
    local directory="$1"
    if [ "$(install_domain)" = "user" ]; then
        case "$directory" in
            /Applications|/Applications/*) printf '~%s' "$directory"; return 0 ;;
            /usr/local/bin) printf '~/.local/bin'; return 0 ;;
            /Library/LaunchDaemons) ;;
            /Library/*) printf '~%s' "$directory"; return 0 ;;
        esac
    fi
    printf '%s' "$directory"
}

# Where a dropped or browsed artifact installs, by its kind, in the
# home folder when the package installs for the user.
# Arguments: absolute source path, fallback destination directory
guess_destination() {
    local artifact_path="$1" fallback_dir="$2"
    local base_name="$(/usr/bin/basename "$artifact_path")"
    # Set by the case below when the artifact's kind names a folder.
    local kind_dir=""
    case "$base_name" in
        *.app)         kind_dir=/Applications ;;
        *.framework)   kind_dir=/Library/Frameworks ;;
        *.prefPane)    kind_dir=/Library/PreferencePanes ;;
        *.qlgenerator) kind_dir=/Library/QuickLook ;;
        *.mdimporter)  kind_dir=/Library/Spotlight ;;
        *.saver)       kind_dir="/Library/Screen Savers" ;;
    esac
    if [ -z "$kind_dir" ] && [ -f "$artifact_path" ] && [ -x "$artifact_path" ]; then
        case "$base_name" in
            *.*) ;;
            *) kind_dir=/usr/local/bin ;;
        esac
    fi
    if [ -n "$kind_dir" ]; then
        printf '%s/%s' "$(domain_directory "$kind_dir")" "$base_name"
        return 0
    fi
    if [ -n "$fallback_dir" ]; then
        printf '%s/%s' "${fallback_dir%/}" "$base_name"
        return 0
    fi
    # No guess. The entry is added with an empty destination and the build's
    # preconditions refuse to run until it is filled in, rather than inventing
    # one silently.
    return 0
}

guess_mode() {
    local artifact_path="$1"
    if is_bundle "$artifact_path" || { [ -f "$artifact_path" ] && [ -x "$artifact_path" ]; }; then
        printf '0755'
    else
        printf '0644'
    fi
}

# Directory of the last payload entry's destination, for the "anything else"
# row of the destination table. Prints nothing when there is no entry yet or
# the last one has no destination.
last_destination_dir() {
    local entry_count="$(payload_count)"
    [ "$entry_count" -gt 0 ] || return 0
    local destination="$(payload_get "$((entry_count - 1))" DESTINATION)"
    [ -n "$destination" ] || return 0
    # "~/x" is a destination too, in a package that installs for the user.
    # dirname treats the "~" as an ordinary first component, so "~/.local/bin/x"
    # gives "~/.local/bin" and a bare "~/x" gives "~".
    case "$destination" in
        /*|'~/'*) ;;
        *) return 0 ;;
    esac
    /usr/bin/dirname "$destination"
}

# --- Scanning a folder for artifacts ------------------------------------------
# How many directory entries one scan may look at before it gives up. A user who
# aims the panel at a home folder or a boot volume has to get an answer and a
# complaint, not a walk that runs for minutes. The number is deliberately far
# above any real build folder: it is a runaway guard, not a policy.
#
# Overridable from the environment so the truncation path can be driven with a
# budget of two rather than by building a tree of twenty thousand files. Same
# reason Tests/50-distribution.test.sh reads PACKAGEBUILDER_REFERENCE_PKG.
PB_SCAN_ENTRY_BUDGET="${PB_SCAN_ENTRY_BUDGET:-20000}"

# Set by scan_artifacts and read by its caller, which reports a scan that was
# cut short rather than passing off a partial answer as a complete one. They are
# plain globals because the walk writes its results to a file: run inside a
# "$(...)" instead, every count it kept would be discarded with the subshell -
# the same trap PackageBuilder.payload.drop.sh documents.
pb_scan_examined=0
pb_scan_truncated=0

# The recursive half of scan_artifacts. Prints one absolute path per line.
scan_artifacts_walk() {
    local dir="$1"
    # Set by the loop below.
    local entry base
    for entry in "$dir"/*; do
        # An unmatched glob is left as the pattern itself, which names nothing.
        # This is also what an unreadable directory looks like from here.
        [ -e "$entry" ] || continue
        if [ "$pb_scan_examined" -ge "$PB_SCAN_ENTRY_BUDGET" ]; then
            pb_scan_truncated=1
            return 0
        fi
        pb_scan_examined=$((pb_scan_examined + 1))
        # -L is asked first and on its own, because -d and -f both follow a
        # symlink and would answer for the target. A link into a tree already
        # being walked would add one artifact twice under two names, and a link
        # back up it would never end.
        if [ -L "$entry" ]; then
            continue
        fi
        if [ -d "$entry" ]; then
            base="$(/usr/bin/basename "$entry")"
            case "$base" in
                # A .dSYM answers yes to is_bundle - it really does carry a
                # Contents/Info.plist - so without this line every scan of a
                # build folder offered to ship the debug symbols alongside the
                # binary they belong to.
                *.dSYM) continue ;;
            esac
            if is_bundle "$entry"; then
                # A bundle is one artifact, not the four hundred files inside
                # it, so the walk stops here rather than descending.
                printf '%s\n' "$entry"
            else
                scan_artifacts_walk "$entry"
            fi
        elif [ -f "$entry" ]; then
            if is_macho_image "$entry"; then
                printf '%s\n' "$entry"
            fi
        fi
    done
    return 0
}

# Find every artifact under a folder and write one absolute path per line to a
# file. Returns non-zero only when the folder cannot be walked at all.
#
# What counts as an artifact: a bundle of any kind (.app, .framework, .prefPane
# and the rest, recognized by Info.plist rather than by extension, so a bundle
# with an unusual extension is still one), and any loose Mach-O image. That is
# what finds build/Release/Widget.app and build/Release/widget in one pass.
#
# Left out on purpose, each because leaving it in made the result useless rather
# than merely longer:
#   - Hidden entries. The glob does not match them, which is the behavior we
#     want: .git and .build hold nothing anyone means to install.
#   - Symlinks, of either kind. See the walk.
#   - .dSYM bundles. See the walk.
#   - Relocatable object files. See is_macho_image.
#
# Ordering is deterministic: the glob sorts each directory and the walk is
# depth-first, so the same folder always produces the same list in the same
# order, and so does the payload built from it.
#
# Arguments: absolute folder path, output file
scan_artifacts() {
    local root="$1" out_file="$2"
    pb_scan_examined=0
    pb_scan_truncated=0
    [ -n "$root" ] && [ -n "$out_file" ] || return 1
    [ -d "$root" ] || return 1
    : > "$out_file" || return 1

    # The root obeys exactly the rule a child directory obeys, and it has to be
    # said here because the walk only ever tests a directory it is about to
    # descend INTO. Without this, choosing Widget.app in the panel - which a
    # folder panel lets you do, and Cmd-Shift-G lets you do to anything -
    # descended into it and offered Contents/MacOS/Widget and every framework
    # inside it as separate artifacts, instead of the one entry meant. Found in
    # review, 2026-08-22.
    case "$(/usr/bin/basename "$root")" in
        *.dSYM) return 0 ;;
    esac
    if is_bundle "$root"; then
        printf '%s\n' "$root" > "$out_file"
        return 0
    fi

    # No "$(...)" around this call, so the two counters the walk keeps are the
    # ones the caller reads afterwards.
    scan_artifacts_walk "$root" > "$out_file"
    return 0
}

# --- Reading a version out of an artifact -------------------------------------
# Print the first version-looking token in a string, or nothing.
first_version_token() {
    local text="$1"
    printf '%s' "$text" \
        | /usr/bin/grep -oE '[0-9]+(\.[0-9]+)+([0-9A-Za-z.+_-]*)?' 2>/dev/null \
        | /usr/bin/head -n 1
}

# Print the version an artifact reports about itself, or nothing.
# Arguments: absolute artifact path, version flag ("" = do not run it)
#
# A bundle answers from its Info.plist. A bare executable only answers when the
# entry carries a version flag, because the alternative is running an arbitrary
# binary the user has not asked us to run.
artifact_version() {
    local artifact_path="$1" version_flag="$2"
    local info_plist="$(bundle_info_plist "$artifact_path")"
    if [ -n "$info_plist" ]; then
        "$plister" get value "$info_plist" /CFBundleShortVersionString 2>/dev/null
        return 0
    fi
    [ -n "$version_flag" ] || return 0
    [ -f "$artifact_path" ] && [ -x "$artifact_path" ] || return 0
    # Every capture of a possibly-failing command ends in "|| true": a tool that
    # exits non-zero must produce an empty version that the caller reports, not
    # a status that ends the handler. stdin is closed as well, so a
    # tool that reads it when given an unknown flag cannot leave the handler
    # waiting forever on a user who has no terminal to type into.
    local first_line="$("$artifact_path" "$version_flag" </dev/null 2>/dev/null | /usr/bin/head -n 1 || true)"
    first_version_token "$first_line"
}

# Print the minimum macOS version an artifact declares, or nothing.
artifact_minos() {
    local artifact_path="$1"
    local info_plist="$(bundle_info_plist "$artifact_path")"
    if [ -n "$info_plist" ]; then
        "$plister" get value "$info_plist" /LSMinimumSystemVersion 2>/dev/null
        return 0
    fi
    local executable="$(artifact_executable "$artifact_path")"
    [ -n "$executable" ] || return 0
    local minos="$(/usr/bin/xcrun vtool -show-build "$executable" 2>/dev/null | /usr/bin/awk '/minos/ {print $2; exit}' || true)"
    printf '%s' "$minos"
}

# --- Editing the payload array ------------------------------------------------
# Create the VERIFY dict of an entry when it has none. plister "set" cannot
# create an intermediate container, so every write below VERIFY
# has to be preceded by this.
ensure_payload_verify() {
    local entry_index="$1" component_index="$2"
    [ -n "$component_index" ] || component_index="$PB_COMPONENT_INDEX"
    if [ -z "$(model_type "$(payload_key "$entry_index" VERIFY "$component_index")")" ]; then
        "$plister" insert VERIFY dict "$(model_file)" "/COMPONENTS/$component_index/PAYLOAD/$entry_index" || return 1
    fi
    return 0
}

# Print an entry's architecture list, one name per line.
payload_archs_get() {
    local entry_index="$1" component_index="$2"
    local arch_count="$(model_count "$(payload_key "$entry_index" VERIFY/ARCHITECTURES "$component_index")")"
    local index=0
    while [ "$index" -lt "$arch_count" ]; do
        printf '%s\n' "$(payload_get "$entry_index" "VERIFY/ARCHITECTURES/$index" "$component_index")"
        index=$((index + 1))
    done
    return 0
}

# Replace an entry's architecture list with a newline-separated one. The array
# is rewritten wholesale rather than edited, so a removed name cannot survive as
# a stale element.
payload_archs_set() {
    local entry_index="$1" arch_list="$2" component_index="$3"
    # Set by the "for" below.
    local arch
    local model="$(model_file)"
    local key="$(payload_key "$entry_index" VERIFY/ARCHITECTURES "$component_index")"
    ensure_payload_verify "$entry_index" "$component_index" || return 1
    "$plister" remove "$model" "$key" 2>/dev/null
    "$plister" set array "$model" "$key" || return 1
    [ -n "$arch_list" ] || return 0
    # Split on newlines through the positional parameters rather than a pipe:
    # a "printf | while read" loop runs in a subshell, so a failed append would
    # report success. Architecture names are bare tokens, so word splitting is
    # safe here in a way it would not be for a path. The function's own
    # arguments were captured into locals above, so "set --" is free to reuse
    # the positional parameters.
    local saved_ifs="$IFS"
    IFS='
'
    set -- $arch_list
    IFS="$saved_ifs"
    for arch in "$@"; do
        [ -n "$arch" ] || continue
        "$plister" append string "$arch" "$model" "$key" || return 1
    done
    return 0
}

# Print "1" when an entry asks for both architectures.
#
# This is a projection, not the whole truth: the checkbox can say "both" or
# "none" and the document can say anything. Everything that has to preserve an
# entry's real list - reordering, most obviously - goes through
# payload_archs_get/set instead.
payload_universal_get() {
    local entry_index="$1"
    # Set by the "for" below.
    local arch
    local has_x86=0 has_arm=0
    local saved_ifs="$IFS"
    IFS='
'
    set -- $(payload_archs_get "$entry_index")
    IFS="$saved_ifs"
    for arch in "$@"; do
        case "$arch" in
            x86_64) has_x86=1 ;;
            arm64) has_arm=1 ;;
        esac
    done
    if [ "$has_x86" = "1" ] && [ "$has_arm" = "1" ]; then printf '1'; else printf '0'; fi
}

# Arguments: index, "1"/"0"
payload_universal_set() {
    local entry_index="$1" universal="$2"
    if [ "$universal" = "1" ]; then
        payload_archs_set "$entry_index" 'x86_64
arm64'
    else
        payload_archs_set "$entry_index" ""
    fi
}

# The Developer ID checkbox and VERIFY.SIGNED_BY are the same setting seen two
# ways. The document stores the authority the signature must carry, which may be
# a full identity a project pinned by hand; the checkbox can only say whether
# there is one. So the checkbox reads as on whenever the field is non-empty, and
# turning it on fills in the certificate class rather than a specific team - the
# broadest assertion that still means "signed with a Developer ID".
DEFAULT_SIGNED_BY="Developer ID Application"

payload_signed_get() {
    local entry_index="$1"
    if [ -n "$(payload_get "$entry_index" VERIFY/SIGNED_BY)" ]; then printf '1'; else printf '0'; fi
}

payload_signed_set() {
    local entry_index="$1" signed="$2"
    ensure_payload_verify "$entry_index" || return 1
    if [ "$signed" = "1" ]; then
        # Turning it back on must not discard a pinned identity that is still
        # there, so an existing value wins over the default.
        if [ -z "$(payload_get "$entry_index" VERIFY/SIGNED_BY)" ]; then
            payload_set "$entry_index" VERIFY/SIGNED_BY "$DEFAULT_SIGNED_BY" || return 1
        fi
    else
        payload_set "$entry_index" VERIFY/SIGNED_BY "" || return 1
    fi
    return 0
}

payload_bool_get() {
    local entry_index="$1" field="$2" component_index="$3"
    case "$(payload_get "$entry_index" "$field" "$component_index")" in
        1|true|TRUE|YES) printf '1' ;;
        *) printf '0' ;;
    esac
}

payload_bool_set() {
    local entry_index="$1" field="$2" flag="$3" component_index="$4"
    ensure_payload_verify "$entry_index" "$component_index" || return 1
    model_set_bool "$(payload_key "$entry_index" "$field" "$component_index")" "$flag"
}

# Append a payload entry for an artifact and print its index.
#
# plister cannot append a container - "append dict" and "add dict" both fail
# with "invalid number of arguments" while "insert <n> dict" works - so growth
# is a count-then-insert.
#
# Arguments: absolute source path
payload_append_from_path() {
    local artifact_path="$1"
    # Set on both branches of the test below.
    local verify_flag

    local destination="$(guess_destination "$artifact_path" "$(last_destination_dir)")"
    local mode="$(guess_mode "$artifact_path")"
    local executable="$(artifact_executable "$artifact_path")"
    # The verify checks only have something to say about a Mach-O,
    # so they start on for one and off for a plain file.
    if [ -n "$executable" ]; then verify_flag=1; else verify_flag=0; fi

    local entry_index="$(payload_count)"
    "$plister" insert "$entry_index" dict "$(model_file)" "/COMPONENTS/$PB_COMPONENT_INDEX/PAYLOAD" || return 1

    # The dict exists from here on, so anything that fails below leaves a
    # half-built entry the window never learns about - the model and the window
    # would disagree, and the phantom would ride into the next save. Every exit
    # past this point removes it first.
    if payload_set "$entry_index" SOURCE "$(store_path "$artifact_path")" &&
       payload_set "$entry_index" DESTINATION "$destination" &&
       payload_set "$entry_index" OWNER root &&
       payload_set "$entry_index" GROUP wheel &&
       payload_set "$entry_index" MODE "$mode" &&
       ensure_payload_verify "$entry_index" &&
       payload_set "$entry_index" VERIFY/VERSION_FLAG "" &&
       payload_universal_set "$entry_index" "$verify_flag" &&
       payload_signed_set "$entry_index" "$verify_flag" &&
       payload_bool_set "$entry_index" VERIFY/HARDENED_RUNTIME "$verify_flag" &&
       payload_bool_set "$entry_index" VERIFY/SECURE_TIMESTAMP "$verify_flag"; then
        printf '%s' "$entry_index"
        return 0
    fi

    dbg "payload_append_from_path: rolling back entry $entry_index"
    payload_remove_at "$entry_index"
    return 1
}

payload_remove_at() {
    local entry_index="$1"
    "$plister" remove "$(model_file)" "/COMPONENTS/$PB_COMPONENT_INDEX/PAYLOAD/$entry_index"
}

# Move an entry one place toward the front or the back of the list.
#
# plister has no move, and the array elements are dicts, so the swap is done by
# writing the whole array out and reading it back with two neighbors exchanged
# would need a second file. Instead the two entries' scalar fields are exchanged
# in place, which is equivalent for the flat shape a payload entry has and needs
# no temporary document. Arguments: index a, index b
payload_swap() {
    local first_index="$1" second_index="$2"
    # "field" is set by the loops below; the two values are set inside them.
    local field first_value second_value

    for field in SOURCE DESTINATION OWNER GROUP MODE; do
        first_value="$(payload_get "$first_index" "$field")"
        second_value="$(payload_get "$second_index" "$field")"
        payload_set "$first_index" "$field" "$second_value" || return 1
        payload_set "$second_index" "$field" "$first_value" || return 1
    done

    ensure_payload_verify "$first_index" || return 1
    ensure_payload_verify "$second_index" || return 1

    for field in VERIFY/SIGNED_BY VERIFY/VERSION_FLAG; do
        first_value="$(payload_get "$first_index" "$field")"
        second_value="$(payload_get "$second_index" "$field")"
        payload_set "$first_index" "$field" "$second_value" || return 1
        payload_set "$second_index" "$field" "$first_value" || return 1
    done

    for field in VERIFY/HARDENED_RUNTIME VERIFY/SECURE_TIMESTAMP; do
        first_value="$(payload_bool_get "$first_index" "$field")"
        second_value="$(payload_bool_get "$second_index" "$field")"
        payload_bool_set "$first_index" "$field" "$second_value" || return 1
        payload_bool_set "$second_index" "$field" "$first_value" || return 1
    done

    # The architecture list is exchanged as a list, not through the universal
    # checkbox's view of it. That checkbox can only say "both" or "none", so
    # swapping through it would read a hand-written ["arm64"] - a perfectly
    # ordinary Apple-Silicon-only tool, and a shape the schema allows and
    # normalize preserves - as "not both", and write back an empty array. One
    # click on the up arrow would delete the entry's only architecture check,
    # moving the row back would not bring it back, and saving would ship the
    # loss. Found in review, 2026-08-06.
    first_value="$(payload_archs_get "$first_index")"
    second_value="$(payload_archs_get "$second_index")"
    payload_archs_set "$first_index" "$second_value" || return 1
    payload_archs_set "$second_index" "$first_value" || return 1
    return 0
}

# --- The inspector ------------------------------------------------------------
# Enable or disable every control that edits the selected payload entry.
set_inspector_enabled() {
    local enabled="$1"
    # Set by the "for" below.
    local view_id
    for view_id in $SOURCE_ID $SOURCE_BROWSE_ID $DESTINATION_ID $DESTINATION_MENU_ID \
                   $OWNER_ID $GROUP_ID $MODE_ID $VERIFY_UNIVERSAL_ID $VERIFY_SIGNED_ID \
                   $VERIFY_HARDENED_ID $VERIFY_TIMESTAMP_ID $VERSION_FLAG_ID; do
        enable_view "$view_id" "$enabled"
    done
    return 0
}

# Blank the inspector and disable it.
#
# Guarded by the loading flag for the same reason push_payload_item_to_window
# is. These ten writes are echoed back as field.changed events, and relying on
# "no row is selected" to discard them means relying on the echoes arriving
# before the user's next click. If a row is selected in between, the echo for
# the source field arrives with a live selection and an empty value, which is a
# blanked SOURCE and a document marked edited. Found in review, 2026-08-06.
clear_payload_inspector() {
    local previous_flag="$(pb_get pb_loading)"
    pb_set pb_loading "$(/bin/date '+%s')"
    set_value "$SOURCE_ID" ""
    set_value "$DESTINATION_ID" ""
    set_value "$OWNER_ID" ""
    set_value "$GROUP_ID" ""
    set_value "$MODE_ID" ""
    set_value "$VERIFY_UNIVERSAL_ID" false
    set_value "$VERIFY_SIGNED_ID" false
    set_value "$VERIFY_HARDENED_ID" false
    set_value "$VERIFY_TIMESTAMP_ID" false
    set_value "$VERSION_FLAG_ID" ""
    set_inspector_enabled 0
    pb_set pb_loading "$previous_flag"
    return 0
}

# Show one payload entry in the inspector. Wrapped in the loading flag so the
# programmatic writes are not mistaken for user edits by field.changed - the
# same guard push_model_to_window uses, and needed here too because selecting a
# row writes eleven controls.
push_payload_item_to_window() {
    local entry_index="$1"
    # The previous flag is restored rather than cleared: this runs both on its
    # own, from a row selection, and inside push_model_to_window's own guarded
    # stretch, where clearing it would expose the rest of that push to
    # field.changed as if the user had typed it.
    local previous_flag="$(pb_get pb_loading)"
    pb_set pb_loading "$(/bin/date '+%s')"
    set_inspector_enabled 1
    set_value "$SOURCE_ID" "$(payload_get "$entry_index" SOURCE)"
    set_value "$DESTINATION_ID" "$(payload_get "$entry_index" DESTINATION)"
    set_value "$OWNER_ID" "$(payload_get "$entry_index" OWNER)"
    set_value "$GROUP_ID" "$(payload_get "$entry_index" GROUP)"
    set_value "$MODE_ID" "$(payload_get "$entry_index" MODE)"
    set_value "$VERIFY_UNIVERSAL_ID" "$(bool_str "$(payload_universal_get "$entry_index")")"
    set_value "$VERIFY_SIGNED_ID" "$(bool_str "$(payload_signed_get "$entry_index")")"
    set_value "$VERIFY_HARDENED_ID" "$(bool_str "$(payload_bool_get "$entry_index" VERIFY/HARDENED_RUNTIME)")"
    set_value "$VERIFY_TIMESTAMP_ID" "$(bool_str "$(payload_bool_get "$entry_index" VERIFY/SECURE_TIMESTAMP)")"
    set_value "$VERSION_FLAG_ID" "$(payload_get "$entry_index" VERIFY/VERSION_FLAG)"
    pb_set pb_loading "$previous_flag"
    return 0
}

# Enable the list buttons that make sense for the current selection.
refresh_payload_buttons() {
    local entry_index="$(selected_payload_index)"
    local entry_count="$(payload_count)"
    if [ -z "$entry_index" ]; then
        enable_view "$PAYLOAD_REMOVE_ID" 0
        enable_view "$PAYLOAD_UP_ID" 0
        enable_view "$PAYLOAD_DOWN_ID" 0
        return 0
    fi
    enable_view "$PAYLOAD_REMOVE_ID" 1
    if [ "$entry_index" -gt 0 ]; then
        enable_view "$PAYLOAD_UP_ID" 1
    else
        enable_view "$PAYLOAD_UP_ID" 0
    fi
    if [ "$entry_index" -lt "$((entry_count - 1))" ]; then
        enable_view "$PAYLOAD_DOWN_ID" 1
    else
        enable_view "$PAYLOAD_DOWN_ID" 0
    fi
    return 0
}

# Adopt a selection: record it, show it, and set the list buttons. An empty
# index clears the selection instead. Arguments: index or ""
show_payload_selection() {
    local entry_index="$1"
    if [ -z "$entry_index" ]; then
        set_selected_payload_index ""
        clear_payload_inspector
        refresh_payload_buttons
        return 0
    fi
    set_selected_payload_index "$entry_index"
    push_payload_item_to_window "$entry_index"
    refresh_payload_buttons
    return 0
}

# Rebuild the table and put the selection back on a chosen row. Every edit that
# changes the shape of the list goes through here, because setting a table's
# rows replaces them and does not move the selection.
# Arguments: index to select, or "" for none
repopulate_payload() {
    local wanted_index="$1"
    local entry_count="$(payload_count)"
    populate_payload_table
    # The list in the sidebar shows this component's entry count, so a payload
    # that changed shape has to be counted again there.
    refresh_component_list
    if [ -n "$wanted_index" ] && [ "$wanted_index" -ge 0 ] && [ "$wanted_index" -lt "$entry_count" ]; then
        select_payload_row "$wanted_index"
        show_payload_selection "$wanted_index"
    else
        deselect_payload_row
        show_payload_selection ""
    fi
    return 0
}

# Fill NAME, VERSION and MIN_OS_VERSION from a just-added artifact, but only
# where the document has nothing yet - typing a version the artifacts do not
# carry is the easy mistake here, and overwriting one the user chose would be a
# worse one. Prints nothing; returns 0 always.
# Arguments: absolute artifact path
fill_project_fields_from_artifact() {
    local artifact_path="$1"
    # Set only inside the three tests below.
    local candidate
    if [ -z "$(model_get /PROJECT/NAME)" ]; then
        candidate="$(/usr/bin/basename "$artifact_path")"
        candidate="${candidate%.*}"
        case "$candidate" in
            '') ;;
            *) model_set /PROJECT/NAME "$candidate" ;;
        esac
    fi
    if [ -z "$(model_get /PROJECT/VERSION)" ]; then
        candidate="$(artifact_version "$artifact_path" "")"
        [ -n "$candidate" ] && model_set /PROJECT/VERSION "$candidate"
    fi
    if [ -z "$(model_get /PROJECT/MIN_OS_VERSION)" ]; then
        candidate="$(artifact_minos "$artifact_path")"
        [ -n "$candidate" ] && model_set /PROJECT/MIN_OS_VERSION "$candidate"
    fi
    return 0
}

# --- Drop payload -------------------------------------------------------------
# Print one dropped path per line, from the JSON context an onDropActionID
# handler receives.
#
# ActionUI builds the context as {"items":[String],"location":{...}} and
# serializes it with NSJSONSerialization, so the paths carry JSON escaping and
# may contain anything a filename may contain. It is parsed with plister rather
# than with grep for that reason - and plister parses files, not strings, so the
# context is written out first. The name is .json because the content is JSON,
# not to work around anything.
#
# DropHelper resolves each item to a plain filesystem path (URL(string:)?.path),
# but an older engine handed over a "file://" URL, so both are accepted.
dropped_paths() {
    local trigger_context="$1"
    # Set once per iteration of the loop below.
    local item
    [ -n "$trigger_context" ] || return 0
    local staging_file="$(state_dir)/drop.json"
    /bin/rm -f "$staging_file"
    printf '%s' "$trigger_context" > "$staging_file" || return 0
    local item_count="$("$plister" get count "$staging_file" /items 2>/dev/null)"
    case "$item_count" in
        ''|*[!0-9]*) /bin/rm -f "$staging_file"; return 0 ;;
    esac
    local index=0
    while [ "$index" -lt "$item_count" ]; do
        item="$("$plister" get value "$staging_file" "/items/$index" 2>/dev/null)"
        case "$item" in
            file://*) item="$(url_to_path "$item")" ;;
        esac
        [ -n "$item" ] && printf '%s\n' "$item"
        index=$((index + 1))
    done
    /bin/rm -f "$staging_file"
    return 0
}

# Decode a file:// URL into a path. Percent-escapes are the only encoding a
# file URL applies, and printf %b turns the \xNN form into the byte itself.
# Backslashes are doubled first: a path may legitimately contain one, and %b
# would otherwise read it as the start of an escape of its own.
url_to_path() {
    local url="$1"
    local path="${url#file://}"
    # "file:///path" leaves an empty authority and "file://localhost/path"
    # leaves the word - and localhost is precisely the form the older CF code
    # this branch exists for used to emit, so without this the compatibility
    # path misses its own main case. Found in review, 2026-08-06.
    case "$path" in
        localhost/*) path="${path#localhost}" ;;
    esac
    path="${path%/}"
    printf '%b' "$(printf '%s' "$path" | /usr/bin/sed 's/\\/\\\\/g; s/%/\\x/g')"
}

# The certificate names in "security find-identity" output that contain the
# given text, each once, in the order listed. The keychain can list one
# certificate twice - two rows with the same SHA-1 - and a menu with a row per
# listing shows the same identity twice, with nothing to tell the rows apart.
# Reads that output on stdin. Arguments: the text a kept name contains
identity_names() {
    /usr/bin/grep -F "$1" \
        | /usr/bin/sed 's/.*"\(.*\)".*/\1/' \
        | /usr/bin/awk '!seen[$0]++'
}

# --- Installer identity picker -----------------------------------------------
# Print the Developer ID Installer identities in the keychain, one per line.
#
# Copied from list_signing_identities in lib.notarize.sh, restricted to its pkg
# branch. The policy matters: an installer certificate is not valid for the
# codesigning policy and does not appear under "-p codesigning" at all, so it
# has to be looked up under "-p basic".
list_installer_identities() {
    /usr/bin/security find-identity -v -p basic 2>/dev/null \
        | identity_names "Developer ID Installer"
}

NO_IDENTITY_LABEL="(no Developer ID Installer certificate found)"
# The tag that row carries. It needs one of its own: the engine drops an option
# whose tag is empty (ActionUI Picker.swift, extractSections - "missing valid
# 'tag'; skipping"), so a row tagged "" was never on screen at all. The menu then
# sat on "Don't Code-sign" while the model said signing was on, on every machine
# with no certificate - the exact disagreement this menu exists to prevent.
# Found in review, 2026-09-12.
NO_IDENTITY_TAG="__pb_no_identity__"

# The row that turns signing off, and the tag it carries.
#
# This replaces a separate "Sign the installer package" checkbox, following
# Notarize.app: not signing is one of the choices in the identity menu rather
# than a second control that has to agree with it. Two controls for one decision
# can disagree - a ticked box with no identity chosen, an identity chosen with
# the box clear - and every such pair is a state the build has to interpret.
#
# The tag cannot collide with a real selection: list_installer_identities only
# ever yields names holding "Developer ID Installer".
NO_SIGN_LABEL="Don't Code-sign"
NO_SIGN_TAG="__pb_no_sign__"

# The title for an identity the document names that this keychain does not have.
# It is offered as a row so the menu can always show what the document says;
# without it the picker would sit on some other row while the model named this
# one, and the window would be describing a different project than the one open.
missing_identity_title() {
    printf '%s - not in this keychain' "$1"
}

# Fill the installer identity picker from the keychain and select the row that
# matches what the document says.
#
# Every state the model can be in has exactly one row, because the menu is now
# the whole of the signing decision - there is no checkbox beside it to carry
# half of it. The rows, in order:
#
#   - one per installed Developer ID Installer certificate
#   - the identity the document names, when this keychain does not have it, so
#     a project built elsewhere still shows what it asks for
#   - "(no ... certificate found)", only when there is nothing else to show and
#     the document still wants signing. A user with no certificate can come
#     back to it from "Don't Code-sign", and doing so turns signing on again.
#   - "Don't Code-sign", always last and always present
#
# The ordered list is also written to identities.txt. The options carry explicit
# tags, so the picker should deliver the tag directly the way the Auth and
# Customize pickers already do - but a Picker's value channel is the 1-based
# option index when options are plain strings, and which of the two
# a runtime-populated picker uses is not something this app has established.
# Keeping the map costs one file and lets the reader below accept either.
refresh_identity_picker() {
    local map_file="$(state_dir)/identities.txt"
    local stored="$(model_get /SIGNING/INSTALLER_IDENTITY)"
    local signing_on="$(model_get_bool /SIGNING/ENABLED)"
    # Set once per iteration below.
    local identity
    # Set only on the branch that records a default identity.
    local wrote

    list_installer_identities > "$map_file"

    local options="" first_identity="" found=0 count=0
    while IFS= read -r identity; do
        [ -n "$identity" ] || continue
        count=$((count + 1))
        [ -n "$first_identity" ] || first_identity="$identity"
        if [ -n "$options" ]; then options="$options,"; fi
        options="$options{\"title\":\"$(json_escape "$identity")\",\"tag\":\"$(json_escape "$identity")\"}"
        if [ "$identity" = "$stored" ]; then
            found=1
        fi
    done < "$map_file"

    # A document naming an identity this machine does not have keeps its stored
    # value - the project is not wrong just because it was opened elsewhere -
    # and the build's preconditions are what refuse it. It gets a row of its own
    # so the menu still shows it, and the row goes in the map so an index-based
    # value channel resolves to the same name.
    if [ -n "$stored" ] && [ "$found" != "1" ]; then
        if [ -n "$options" ]; then options="$options,"; fi
        options="$options{\"title\":\"$(json_escape "$(missing_identity_title "$stored")")\",\"tag\":\"$(json_escape "$stored")\"}"
        printf '%s\n' "$stored" >> "$map_file"
        count=$((count + 1))
        found=1
    fi

    # Only drawn when the keychain has nothing and the document names nothing,
    # and only while the document still asks to be signed. It explains the
    # state rather than offering a certificate: without it that state would
    # have to borrow the "Don't Code-sign" row, and the window would then say
    # signing is off while the model says it is on. Choosing it again after
    # "Don't Code-sign" is the one way back to "sign, with nothing chosen", and
    # field.changed turns ENABLED on for it.
    local no_identity_row=0
    if [ "$count" = "0" ] && [ -z "$stored" ] && [ "$signing_on" = "1" ]; then
        options="{\"title\":\"$(json_escape "$NO_IDENTITY_LABEL")\",\"tag\":\"$(json_escape "$NO_IDENTITY_TAG")\"}"
        no_identity_row=1
        # An empty line, so the map holds one line per row ahead of the decline
        # whatever those rows are. That is the only thing that lets an index be
        # resolved without knowing which rows were drawn, and the reader below
        # turns the empty line back into NO_IDENTITY_TAG.
        printf '\n' > "$map_file"
    fi

    if [ -n "$options" ]; then options="$options,"; fi
    options="$options{\"title\":\"$(json_escape "$NO_SIGN_LABEL")\",\"tag\":\"$(json_escape "$NO_SIGN_TAG")\"}"

    set_property "$IDENTITY_PICKER_ID" options "[$options]"
    enable_view "$IDENTITY_PICKER_ID" 1

    # Which row the document is on. Writing it always, rather than only when it
    # changed, keeps the menu from sitting on whatever row the previous document
    # left it on.
    local selected=""
    if [ "$signing_on" != "1" ]; then
        selected="$NO_SIGN_TAG"
    elif [ -n "$stored" ]; then
        selected="$stored"
    elif [ "$no_identity_row" = "1" ]; then
        selected="$NO_IDENTITY_TAG"
    elif [ -n "$first_identity" ]; then
        # Signing is on and the document names no identity, which a new document
        # reaches when no default has been remembered yet. The first certificate
        # is selected AND written to the model: a menu showing a certificate the
        # document does not name is the disagreement this whole design exists to
        # prevent, and the build would refuse with "no installer identity is
        # chosen" while the window plainly showed one.
        #
        # Not an edit, so it does not mark the document dirty - the same footing
        # apply_new_document_defaults puts its remembered identity on.
        #
        # This is the only write in a function whose job is otherwise to read,
        # and push_model_to_window runs with the model lock RELEASED - main.init
        # never takes it, and both importers release it before they call - so
        # the lock is taken here rather than assumed. It is uncontended at the
        # moments this runs (window open, and just after an import), where the
        # mkdir succeeds on the first attempt and nothing waits.
        selected="$first_identity"
        if model_lock; then
            model_set /SIGNING/INSTALLER_IDENTITY "$first_identity"
            wrote=$?
            model_unlock
            if [ "$wrote" -ne 0 ]; then
                dbg "identity picker: could not record [$first_identity] as the identity"
            fi
        else
            dbg "identity picker: model busy, [$first_identity] not recorded"
        fi
        dbg "identity picker: no identity named, defaulting to [$first_identity]"
    fi

    local previous_flag="$(pb_get pb_loading)"
    pb_set pb_loading "$(/bin/date '+%s')"
    set_value "$IDENTITY_PICKER_ID" "$selected"
    pb_set pb_loading "$previous_flag"
    return 0
}

# Turn whatever the identity picker delivered into an identity name: the name
# itself when the picker used its tags, the NO_SIGN_TAG or NO_IDENTITY_TAG
# sentinel when the "Don't Code-sign" or "(no ... found)" row was chosen, or the
# nth line of the map when the picker delivered a 1-based index.
#
# identities.txt holds one line per row ahead of the decline - a certificate, an
# identity the document names that this keychain lacks, or a single empty line
# standing for the "(no ... found)" explanation, which comes back out as
# NO_IDENTITY_TAG so both value channels say the same thing about that row.
# "Don't Code-sign" is always the row after the last of them and is deliberately
# not in the map, so its index is the line count plus one however many rows the
# menu happened to draw. An index past that belongs to no row: print nothing,
# and let the caller decline to write rather than invent an identity out of a
# number.
resolve_identity_value() {
    local delivered="$1"
    [ -n "$delivered" ] || return 0
    if [ "$delivered" = "$NO_SIGN_TAG" ] || [ "$delivered" = "$NO_IDENTITY_TAG" ]; then
        printf '%s' "$delivered"
        return 0
    fi
    case "$delivered" in
        ''|*[!0-9]*) printf '%s' "$delivered"; return 0 ;;
    esac

    local map_file="$(state_dir)/identities.txt"
    # Every line, empty ones included - the count is rows, not identities.
    local row_count="$(/usr/bin/grep -c '' "$map_file" 2>/dev/null)"
    [ -n "$row_count" ] || row_count=0

    if [ "$delivered" = "$((row_count + 1))" ]; then
        printf '%s' "$NO_SIGN_TAG"
        return 0
    fi
    if [ "$delivered" -gt "$row_count" ]; then
        return 0
    fi

    # An empty line here is the explanation row.
    local line="$(/usr/bin/sed -n "${delivered}p" "$map_file" 2>/dev/null)"
    if [ -n "$line" ]; then printf '%s' "$line"; else printf '%s' "$NO_IDENTITY_TAG"; fi
}

# --- Application identity picker ---------------------------------------------
# The identity the build signs staged artifacts with when they arrive with no
# signature, or only an ad-hoc one (lib.packagebuilder.build.sh, "Signing what
# arrives unsigned"). A Developer ID Application certificate, which codesign
# looks up under the codesigning policy.
list_application_identities() {
    /usr/bin/security find-identity -v -p codesigning 2>/dev/null \
        | identity_names "Developer ID Application"
}

# Succeed when the named application identity is in the keychain. Compared as a
# whole line, for the reason identity_is_present gives.
application_identity_is_present() {
    local wanted="$1"
    [ -n "$wanted" ] || return 1
    list_application_identities | /usr/bin/grep -qxF "$wanted"
}

# The row that leaves artifacts as they are, and the tag it carries. The tag
# cannot collide with an identity: every one of those holds "Developer ID
# Application".
NO_ARTIFACT_SIGN_LABEL="Don't Sign Artifacts"
NO_ARTIFACT_SIGN_TAG="__pb_no_artifact_sign__"

# Fill the application identity picker from the keychain and select the row the
# document names.
#
# Simpler than the installer picker, because this one is off unless asked for:
# an empty SIGNING.APPLICATION_IDENTITY is the "Don't Sign Artifacts" row, so
# there is no separate flag to agree with and no default to pick. The rows are
# every installed certificate, then the identity the document names when this
# keychain lacks it (so the menu shows what the document says), then "Don't Sign
# Artifacts". The ordered identities go to application_identities.txt for the
# same reason identities.txt exists: a 1-based index resolves through it.
refresh_application_identity_picker() {
    local map_file="$(state_dir)/application_identities.txt"
    local stored="$(model_get /SIGNING/APPLICATION_IDENTITY)"
    # Set once per iteration below.
    local identity

    list_application_identities > "$map_file"

    local options="" found=0
    while IFS= read -r identity; do
        [ -n "$identity" ] || continue
        if [ -n "$options" ]; then options="$options,"; fi
        options="$options{\"title\":\"$(json_escape "$identity")\",\"tag\":\"$(json_escape "$identity")\"}"
        if [ "$identity" = "$stored" ]; then
            found=1
        fi
    done < "$map_file"

    if [ -n "$stored" ] && [ "$found" != "1" ]; then
        if [ -n "$options" ]; then options="$options,"; fi
        options="$options{\"title\":\"$(json_escape "$(missing_identity_title "$stored")")\",\"tag\":\"$(json_escape "$stored")\"}"
        printf '%s\n' "$stored" >> "$map_file"
    fi

    if [ -n "$options" ]; then options="$options,"; fi
    options="$options{\"title\":\"$(json_escape "$NO_ARTIFACT_SIGN_LABEL")\",\"tag\":\"$(json_escape "$NO_ARTIFACT_SIGN_TAG")\"}"

    set_property "$APPLICATION_IDENTITY_ID" options "[$options]"
    enable_view "$APPLICATION_IDENTITY_ID" 1

    local selected="$stored"
    [ -n "$selected" ] || selected="$NO_ARTIFACT_SIGN_TAG"
    local previous_flag="$(pb_get pb_loading)"
    pb_set pb_loading "$(/bin/date '+%s')"
    set_value "$APPLICATION_IDENTITY_ID" "$selected"
    pb_set pb_loading "$previous_flag"
    return 0
}

# Turn what the application identity picker delivered into the value the model
# stores: an identity, or empty for "Don't Sign Artifacts". A tag comes back as
# itself; a 1-based index resolves through application_identities.txt, with the
# row after the last line being "Don't Sign Artifacts". Prints NO_ARTIFACT_SIGN_TAG
# for that row, so the caller can tell it from a value that matched nothing,
# which prints nothing at all.
resolve_application_identity_value() {
    local delivered="$1"
    [ -n "$delivered" ] || return 0
    case "$delivered" in
        ''|*[!0-9]*) printf '%s' "$delivered"; return 0 ;;
    esac

    local map_file="$(state_dir)/application_identities.txt"
    local row_count="$(/usr/bin/grep -c '' "$map_file" 2>/dev/null)"
    [ -n "$row_count" ] || row_count=0

    if [ "$delivered" = "$((row_count + 1))" ]; then
        printf '%s' "$NO_ARTIFACT_SIGN_TAG"
        return 0
    fi
    if [ "$delivered" -lt 1 ] || [ "$delivered" -gt "$row_count" ]; then
        return 0
    fi
    /usr/bin/sed -n "${delivered}p" "$map_file" 2>/dev/null
}

# --- Field map ---------------------------------------------------------------
# The single place where the window's view ids and the document schema meet.
# Print the model key path a scalar control writes to. Arguments: view id
field_key_path() {
    local view_id="$1"
    case "$view_id" in
        "$ARTIFACTS_DIR_ID")     printf '/PROJECT/ARTIFACTS_DIR' ;;
        "$NAME_ID")              printf '/PROJECT/NAME' ;;
        "$COMPONENT_TITLE_ID")   component_key TITLE ;;
        "$IDENTIFIER_ID")        component_key IDENTIFIER ;;
        "$VERSION_ID")           printf '/PROJECT/VERSION' ;;
        "$INSTALL_LOCATION_ID")  component_key INSTALL_LOCATION ;;
        "$AUTH_ID")              component_key AUTH ;;
        "$OVERWRITE_ID")         component_key OVERWRITE_PERMISSIONS ;;
        "$RELOCATABLE_ID")       component_key RELOCATABLE ;;
        "$PREINSTALL_ID")        component_key PREINSTALL ;;
        "$POSTINSTALL_ID")       component_key POSTINSTALL ;;
        "$ADD_TO_PATH_ID")       component_key ADD_TO_PATH ;;
        "$COMPONENT_VERSION_ID")     component_key VERSION ;;
        "$COMPONENT_DESCRIPTION_ID") component_key DESCRIPTION ;;
        "$COMPONENT_SELECTED_ID")    component_key SELECTED ;;
        "$TITLE_ID")             printf '/DISTRIBUTION/TITLE' ;;
        "$MIN_OS_ID")            printf '/PROJECT/MIN_OS_VERSION' ;;
        "$CUSTOMIZE_ID")         printf '/DISTRIBUTION/CUSTOMIZE' ;;
        "$DOMAIN_ID")            printf '/DISTRIBUTION/DOMAIN' ;;
        "$REQUIRE_SCRIPTS_ID")   printf '/DISTRIBUTION/REQUIRE_SCRIPTS' ;;
        "$README_ID")            printf '/DISTRIBUTION/RESOURCES/README' ;;
        "$LICENSE_ID")           printf '/DISTRIBUTION/RESOURCES/LICENSE' ;;
        "$WELCOME_ID")           printf '/DISTRIBUTION/RESOURCES/WELCOME' ;;
        "$CONCLUSION_ID")        printf '/DISTRIBUTION/RESOURCES/CONCLUSION' ;;
        "$BACKGROUND_ID")        printf '/DISTRIBUTION/RESOURCES/BACKGROUND' ;;
        "$OUTPUT_DIR_ID")        printf '/PROJECT/OUTPUT_DIR' ;;
        "$PACKAGE_NAME_ID")      printf '/PROJECT/PACKAGE_NAME' ;;
        "$IDENTITY_PICKER_ID")   printf '/SIGNING/INSTALLER_IDENTITY' ;;
        "$APPLICATION_IDENTITY_ID") printf '/SIGNING/APPLICATION_IDENTITY' ;;
        *) printf '' ;;
    esac
}

# Print "bool" or "string" for a scalar control. Arguments: view id
field_kind() {
    local view_id="$1"
    case "$view_id" in
        "$OVERWRITE_ID"|"$RELOCATABLE_ID"|"$COMPONENT_SELECTED_ID"|\
        "$REQUIRE_SCRIPTS_ID") printf 'bool' ;;
        *) printf 'string' ;;
    esac
}

# Succeed when a view id belongs to the payload inspector, whose key path
# depends on which row is selected rather than on the view id alone.
is_payload_field() {
    local view_id="$1"
    case "$view_id" in
        "$SOURCE_ID"|"$DESTINATION_ID"|"$OWNER_ID"|"$GROUP_ID"|"$MODE_ID"|\
        "$VERIFY_UNIVERSAL_ID"|"$VERIFY_SIGNED_ID"|"$VERIFY_HARDENED_ID"|\
        "$VERIFY_TIMESTAMP_ID"|"$VERSION_FLAG_ID") return 0 ;;
    esac
    return 1
}

# Succeed when a view id is one of the four verify toggles, which are stored in
# shapes a plain bool write cannot reach.
is_verify_toggle() {
    local view_id="$1"
    case "$view_id" in
        "$VERIFY_UNIVERSAL_ID"|"$VERIFY_SIGNED_ID"|"$VERIFY_HARDENED_ID"|"$VERIFY_TIMESTAMP_ID")
            return 0 ;;
    esac
    return 1
}

# Succeed when a view id edits what the component list shows. The title column
# is the component's TITLE, and component_title falls back to the last element
# of the identifier when there is none - so both controls can rename a row.
is_component_column_field() {
    local view_id="$1"
    case "$view_id" in
        "$COMPONENT_TITLE_ID"|"$IDENTIFIER_ID") return 0 ;;
    esac
    return 1
}

# Succeed when a view id edits what one of the table's two visible columns
# shows - the source's name or the destination - so an edit to it has to be
# repeated in the table.
is_payload_column_field() {
    local view_id="$1"
    case "$view_id" in
        "$SOURCE_ID"|"$DESTINATION_ID") return 0 ;;
    esac
    return 1
}

# The same idea one level down: the field of the *selected payload entry* a
# control writes to, relative to the entry. Kept apart from field_key_path
# because these controls have no fixed key path - theirs depends on which row
# is selected, which is state rather than layout.
# Prints nothing for a view that does not edit a payload entry.
payload_field_key() {
    local view_id="$1"
    case "$view_id" in
        "$SOURCE_ID")       printf 'SOURCE' ;;
        "$DESTINATION_ID")  printf 'DESTINATION' ;;
        "$OWNER_ID")        printf 'OWNER' ;;
        "$GROUP_ID")        printf 'GROUP' ;;
        "$MODE_ID")         printf 'MODE' ;;
        "$VERSION_FLAG_ID") printf 'VERIFY/VERSION_FLAG' ;;
        *) printf '' ;;
    esac
}

# Print the destination a preset menu item fills in, without the artifact's own
# basename, which the handler appends.
destination_preset() {
    local view_id="$1"
    case "$view_id" in
        "$PRESET_APPLICATIONS_ID")   printf '/Applications' ;;
        "$PRESET_USR_LOCAL_BIN_ID")  printf '/usr/local/bin' ;;
        "$PRESET_FRAMEWORKS_ID")     printf '/Library/Frameworks' ;;
        "$PRESET_APP_SUPPORT_ID")    printf '/Library/Application Support/${NAME}' ;;
        "$PRESET_LAUNCHDAEMONS_ID")  printf '/Library/LaunchDaemons' ;;
        "$PRESET_LAUNCHAGENTS_ID")   printf '/Library/LaunchAgents' ;;
        "$PRESET_PREFPANES_ID")      printf '/Library/PreferencePanes' ;;
        *) printf '' ;;
    esac
}

# --- Paths --------------------------------------------------------------------
# Canonicalize a file or directory path, resolving symlinks all the way down.
# Prints nothing and returns 1 on failure. Arguments: path
#
# Copied from lib.notarize.sh, whose review pass earned the symlink handling: a
# file's final component cannot be resolved by "cd -P", so it is resolved by
# hand; and "cd -P" rather than plain cd keeps a relative link's ".." from being
# collapsed lexically against the wrong directory.
canonical_path() {
    local path="$1"
    # "dir" is declared apart from its assignments because they are guarded by
    # "|| return 1": written as "local dir=$(...)" the guard would test local's
    # own status, which is always 0, and a failed cd would go unnoticed.
    # "link" is set inside the loop below.
    local dir link
    if [ -d "$path" ]; then
        dir="$(cd -P "$path" 2>/dev/null && /bin/pwd -P)" || return 1
        [ -n "$dir" ] || return 1
        printf '%s' "$dir"
        return 0
    fi

    local target="$path"
    local hops=0
    while [ -L "$target" ] && [ "$hops" -lt 40 ]; do
        link="$(/usr/bin/readlink "$target")"
        [ -n "$link" ] || break
        case "$link" in
            /*) target="$link" ;;
            *) target="$(/usr/bin/dirname "$target")/$link" ;;
        esac
        hops=$((hops + 1))
    done
    # Still a symlink means a loop, or a chain longer than the loop allows.
    [ -L "$target" ] && return 1

    dir="$(/usr/bin/dirname "$target")"
    local base="$(/usr/bin/basename "$target")"
    dir="$(cd -P "$dir" 2>/dev/null && /bin/pwd -P)" || return 1
    [ -n "$dir" ] || return 1
    printf '%s/%s' "$dir" "$base"
}

# --- Cleanup ------------------------------------------------------------------
# Remove this window's scratch directory and clear its pasteboard flags. Called
# on every close path, dirty or clean - but never on a path where a save failed
# or was canceled, because the model file is the only copy of the user's work.
cleanup_state() {
    local dir="${TMPDIR:-/tmp}/packagebuilder-state-${document_uuid}"
    # rm -rf runs only on a path that is one of ours. In a
    # case pattern "?" and "*" both match "/", so the uuid is checked separately
    # for a path separator or a parent reference rather than trusted to the glob.
    case "$document_uuid" in
        ''|*/*|*..*)
            dbg "cleanup_state: refusing suspicious uuid [$document_uuid]"
            return 1
            ;;
    esac
    case "$dir" in
        */packagebuilder-state-?*) /bin/rm -rf "$dir" ;;
        *) return 1 ;;
    esac
    pb_set pb_loading ""
    pb_set pb_close_after_save ""
    pb_set pb_busy ""
    return 0
}

# Tests/packagebuilder.itest.sh - PackageBuilder through the real engine (appletbuilder itest, OMC 5.5).
#
# The omctest suites (*.test.sh) run PackageBuilder's handlers one at a time with stand-in tools;
# this file launches the applet itself: the new project at launch, Import Built Package through
# the file chooser its handler asks for (answered by the test), and Export Packaging Script through
# its SAVE_AS_DIALOG. Both commands have WAIT_FOR_TASK_COMPLETION, which OMC 5.5 reworked. Save As,
# a menu bar command for the key window (which a test launch does not have), runs as the window's
# subcommand (itest_run --window), as its menu item would. The package is built here with pkgbuild
# from a two-file payload; the test's files and the applet's HOME and TMPDIR (where its window
# state lives) are all inside $ITEST_WORK, and nothing is installed or signed.

eval "$(/usr/bin/sed -n 's/^\([A-Z][A-Z0-9_]*_ID\)=\([0-9][0-9]*\)$/\1=\2/p' \
    "$ITEST_APP/Contents/Resources/Scripts/lib.packagebuilder.sh")"
EXPORT_SCRIPT_BTN_ID=326
IMPORT_PKG_BTN_ID=328
check "the view ids imported from lib.packagebuilder.sh" "130 133 220" "$IDENTIFIER_ID $INSTALL_LOCATION_ID $STATUS_ID"

PAYLOAD="$ITEST_WORK/payload"
/bin/mkdir -p "$PAYLOAD/bin"
printf '#!/bin/sh\necho itest\n' > "$PAYLOAD/bin/itest-tool"
printf 'readme\n' > "$PAYLOAD/README.txt"
SAMPLE_PKG="$ITEST_WORK/itest-sample.pkg"
/usr/bin/pkgbuild --quiet --root "$PAYLOAD" --identifier com.example.omcitest.sample --version 1.2.3 \
    --install-location /usr/local/omcitest "$SAMPLE_PKG"
check "the sample package was built" "yes" "$([ -s "$SAMPLE_PKG" ] && printf yes || printf no)"

section "The launch opens a new project"
itest_wait_idle 60
window="$(itest_windows)"
check "one window" "1" "$(printf '%s\n' "$window" | /usr/bin/grep -c .)"
check "a new project" "New project" "$(itest_value "$window" "$STATUS_ID")"

section "Import Built Package takes the package from its chooser"
itest_answer_open "$SAMPLE_PKG"
check "the button fires PackageBuilder.import.pkg" "PackageBuilder.import.pkg" "$(itest_click "$window" "$IMPORT_PKG_BTN_ID")"
itest_wait_idle 120
check "a file chooser was asked for" "open" "$(itest_panel last kind)"
check "the import's own" "Choose a built package to import" "$(itest_panel last message)"
check "and answered" "false" "$(itest_panel last canceled)"
check "the status reports the import" "Imported itest-sample.pkg - set the artifacts folder, then save" "$(itest_value "$window" "$STATUS_ID")"
check "the identifier came across" "com.example.omcitest.sample" "$(itest_value "$window" "$IDENTIFIER_ID")"
check "and the install location" "/usr/local/omcitest" "$(itest_value "$window" "$INSTALL_LOCATION_ID")"

section "Export Packaging Script writes where the user chose"
itest_answer_save "$ITEST_WORK/build-itest.sh"
check "the button fires PackageBuilder.export.script" "PackageBuilder.export.script" "$(itest_click "$window" "$EXPORT_SCRIPT_BTN_ID")"
itest_wait_idle 120
check "a save panel" "save" "$(itest_panel last kind)"
check "offering the script's default name" "makepkg.sh" "$(itest_panel last defaultName)"
check "the status reports the export" "Exported build-itest.sh" "$(itest_value "$window" "$STATUS_ID")"
check "the script was written" "yes" "$([ -s "$ITEST_WORK/build-itest.sh" ] && printf yes || printf no)"
check_contains "for the imported identifier" "com.example.omcitest.sample" "$(/bin/cat "$ITEST_WORK/build-itest.sh" 2>/dev/null)"

section "A canceled chooser imports nothing"
itest_answer_cancel
check "the button fires the import again" "PackageBuilder.import.pkg" "$(itest_click "$window" "$IMPORT_PKG_BTN_ID")"
itest_wait_idle 60
check "the chooser was canceled" "true" "$(itest_panel last canceled)"
check "the status still reports the export" "Exported build-itest.sh" "$(itest_value "$window" "$STATUS_ID")"

section "Save As writes the project where the user chose"
itest_answer_save "$ITEST_WORK/itest-project.pkgbld"
itest_run PackageBuilder.save.as --window "$window" > /dev/null
itest_wait_idle 120
check "a save panel" "save" "$(itest_panel last kind)"
check "with the command's message" "Save PackageBuilder Project As" "$(itest_panel last message)"
check "offering the new project's name" "Untitled.pkgbld" "$(itest_panel last defaultName)"
check "the status reports the save" "Saved itest-project.pkgbld" "$(itest_value "$window" "$STATUS_ID")"
check "the project was written" "yes" "$([ -f "$ITEST_WORK/itest-project.pkgbld" ] && printf yes || printf no)"
check_contains "with the imported identifier" "com.example.omcitest.sample" "$(/bin/cat "$ITEST_WORK/itest-project.pkgbld" 2>/dev/null)"

# The project is saved now. Should the quit still ask about unsaved changes, the answer is Don't
# Save, so the harness's quit takes the same path every run.
alert_answer 1

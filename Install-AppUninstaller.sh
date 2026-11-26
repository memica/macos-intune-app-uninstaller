#!/bin/bash
#
# App Uninstaller - installation script for Intune (macOS shell script)
#
# Run as root by Intune. Installs:
#   - the uninstall script (AppDelete.sh) and the banner image
#   - a small root helper + a sudoers rule that lets the user start exactly that helper as root
#   - the launcher app App Uninstaller.app
#   - a LaunchAgent that puts a shortcut on the Desktop at every login if it is missing
#   - a LaunchAgent that checks the shortcut every 15 minutes and recreates it if it was deleted
#
# The embedded AppDelete.sh is adapted from "AppDelete" by Scott E. Kendall
# (https://github.com/ScottEKendall/JAMF-Pro-Scripts, GPL-3.0) and modified for Intune.
# This work is licensed under the GNU General Public License v3.0, see LICENSE.
#
VERSION="1.0"

# "true" = put a copy of the logs on the user's Desktop (AppUninstaller-log.txt).
# "false" = no copy. A copy created earlier is removed from the Desktop.
COPY_LOGS_TO_DESKTOP="false"

# SwiftDialog draws all windows and must be installed (3.1.0 or later).
# "false" = SwiftDialog is deployed separately as its own app in Intune (default here).
# "true"  = the script downloads it from the publisher's GitHub, verifies the signature and installs it.
INSTALL_SWIFTDIALOG="false"
SWIFTDIALOG_MIN_VERSION="3.1.0"
SWIFTDIALOG_SIGNER="Bart Reardon"      # name in the package's Developer ID Installer certificate
SWIFTDIALOG_TEAM_ID=""                 # optional: set a Team ID (logged at install time) for a stricter check
SWIFTDIALOG_FALLBACK_URL="https://github.com/swiftDialog/swiftDialog/releases/download/v3.1.0/dialog-3.1.0-4994.pkg"

export PATH="/usr/bin:/bin:/usr/sbin:/sbin"

BASE="/Library/Application Support/AppUninstaller"
HELPER_DIR="/Library/PrivilegedHelperTools"
RUNNER="$HELPER_DIR/local.appuninstaller-run"
SUDOERS="/etc/sudoers.d/appuninstaller"
APP="/Applications/App Uninstaller.app"
AGENT="/Library/LaunchAgents/local.appuninstaller.shortcut.plist"
AGENT_CHECK="/Library/LaunchAgents/local.appuninstaller.shortcutcheck.plist"   # checks the shortcut every 15 minutes
VERSION_FILE="$BASE/.installed-version"
LOG="$BASE/logs/install.log"

if [[ $EUID -ne 0 ]]; then
    echo "This script must be run as root."
    exit 1
fi

mkdir -p "$BASE/logs"
chown root:wheel "$BASE"
chmod 755 "$BASE"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "$LOG"; }
printf 'COPY_LOGS_TO_DESKTOP="%s"\n' "$COPY_LOGS_TO_DESKTOP" > "$BASE/settings.conf"
chown root:wheel "$BASE/settings.conf"; chmod 644 "$BASE/settings.conf"
b64dec() { /usr/bin/base64 -D 2>/dev/null || /usr/bin/base64 -d; }

# Skip if the same version is already installed
if [[ -f "$VERSION_FILE" && "$(cat "$VERSION_FILE")" == "$VERSION" && -d "$APP" && -f "$AGENT" && -f "$AGENT_CHECK" && -f "$RUNNER" && -f "$SUDOERS" ]] \
   && { [[ "$INSTALL_SWIFTDIALOG" != "true" ]] || [[ -x /usr/local/bin/dialog ]]; }; then
    log "Version $VERSION is already installed, nothing to do."
    [[ -x "$BASE/MakeLogCopy.sh" ]] && "$BASE/MakeLogCopy.sh" >/dev/null 2>&1
    exit 0
fi

log "=== Installing App Uninstaller version $VERSION ==="
log "macOS $(sw_vers -productVersion 2>/dev/null) ($(uname -m))"

# --- Unload the shortcut agents of the logged-in user (upgrade case) -----------
CONSOLE_USER=$(stat -f%Su /dev/console 2>/dev/null)
if [[ -n "$CONSOLE_USER" && "$CONSOLE_USER" != "root" && "$CONSOLE_USER" != "loginwindow" ]]; then
    CONSOLE_UID=$(id -u "$CONSOLE_USER")
    launchctl bootout "gui/$CONSOLE_UID/local.appuninstaller.shortcut" 2>/dev/null
    launchctl bootout "gui/$CONSOLE_UID/local.appuninstaller.shortcutcheck" 2>/dev/null
else
    CONSOLE_UID=""
fi

# --- The uninstall script -----------------------------------------------
cat > "$BASE/AppDelete.sh" <<'AVI_APPDELETE_EOF'
#!/bin/zsh
#
# AppDelete
# Purpose: Allow end users to delete apps / folders using Swift Dialog
#
# Written: 8/3/2022
# Last updated: 04/01/2026
#
# 1.0 - Initial Release
# 1.1 - Major code cleanup & documentation
#		Structured code to be more inline / consistent across all apps
# 1.2 - Remove the MAC_HADWARE_CLASS item as it was misspelled and not used anymore...
# 2.0 - Bumped Swift Dialog min version to 2.5.0
#		NEW: Added option to allow folders to be deleted (ALLOWED_FOLDERS)
#		Put shadows in the banner text
# 		Reordered sections to better show what can be modified
# 2.1 - Added option to sort array (case insensitive) after the application scan & folders added 
# 2.2 - Code cleanup
#       Added feature to read in defaults file
#       removed unnecessary variables.
#       Fixed typos
# 2.3 - Add logic in the delete_files section to not continue processing if name is blank
#		Fixed issue with reading in the defaults file and setting the variables.
# 2.4	Changed JAMF 'policy -trigger' to 'JAMF policy -event'
#       Optimized "Common" section for better performance
#       Fixed variable names in the defaults file section
# 2.5 - Updated SD Version requirements to 3.1.0
#       Added ability to set subtitle, color, and padding from defaults file
# 3.0 - Rebuilt selection handling using valid JSON and jq
#       Added support for multiple application search locations
#       Added exact-path tracking for discovered applications and approved folders
#       Added exact-name validation before deletion
#       Added protected-application revalidation
#       Added symlink and path-boundary protection
#       Added verified deletion results
#       Added secure temporary-file creation and cleanup
#       Added explicit handling for empty selections and dialog errors
#       Improved prerequisite and error propagation

######################################################################################################
#
# Global "Common" variables
#
######################################################################################################
#set -x
SCRIPT_NAME="AppDelete"
PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin"
LOGGED_IN_USER=$( scutil <<< "show State:/Users/ConsoleUser" | awk '/Name :/ && ! /loginwindow/ { print $3 }' )
USER_DIR=$( dscl . -read /Users/${LOGGED_IN_USER} NFSHomeDirectory | awk '{ print $2 }' )

FREE_DISK_SPACE=$(($( /usr/sbin/diskutil info / | /usr/bin/grep "Free Space" | /usr/bin/awk '{print $6}' | /usr/bin/cut -c 2- ) / 1024 / 1024 / 1024 ))
MACOS_NAME=$(sw_vers -productName)
MACOS_VERSION=$(sw_vers -productVersion)
MAC_RAM=$(($(sysctl -n hw.memsize) / 1024**3))" GB"
MAC_CPU=$(sysctl -n machdep.cpu.brand_string)

ICON_FILES="/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/"

# Swift Dialog version requirements

SW_DIALOG="/usr/local/bin/dialog"
MIN_SD_REQUIRED_VERSION="3.1.0"

SD_DIALOG_GREETING=$((){print Good ${argv[2+($1>11)+($1>18)]}} ${(%):-%D{%H}} morning afternoon evening)

# Make some temp files for this app

JSON_OPTIONS=$(/usr/bin/mktemp "/var/tmp/${SCRIPT_NAME}.dialog.XXXXXX") || {
    print -u2 -r -- "ERROR: Unable to create SwiftDialog JSON file."
    exit 1
}

TMP_FILE_STORAGE=$(/usr/bin/mktemp "/var/tmp/${SCRIPT_NAME}.output.XXXXXX") || {
    print -u2 -r -- "ERROR: Unable to create SwiftDialog output file."
    /bin/rm -f -- "$JSON_OPTIONS"
    exit 1
}

if ! /bin/chmod 644 "$JSON_OPTIONS"; then
    print -u2 -r -- "ERROR: Unable to set permissions on ${JSON_OPTIONS}."
    /bin/rm -f -- "$JSON_OPTIONS" "$TMP_FILE_STORAGE"
    exit 1
fi

if ! /bin/chmod 600 "$TMP_FILE_STORAGE"; then
    print -u2 -r -- "ERROR: Unable to secure ${TMP_FILE_STORAGE}."
    /bin/rm -f -- "$JSON_OPTIONS" "$TMP_FILE_STORAGE"
    exit 1
fi

trap 'cleanup_and_exit $?' EXIT
trap 'cleanup_and_exit 130' INT
trap 'cleanup_and_exit 143' TERM

###################################################
#
# App Specific variables (Feel free to change these)
#
###################################################

# See if there is a "defaults" file...if so, read in the contents
DEFAULTS_DIR="/Library/Managed Preferences/com.example.appuninstaller.plist"
echo "Setting Default values"
SUPPORT_DIR=$(defaults read "$DEFAULTS_DIR" SupportFiles 2>/dev/null) || SUPPORT_DIR="/Library/Application Support/AppUninstaller"
SD_BANNER_IMAGE=$(defaults read "$DEFAULTS_DIR" BannerImage 2>/dev/null) || SD_BANNER_IMAGE="SD_BannerImage.png"
BANNER_TEXT_PADDING=$(defaults read "$DEFAULTS_DIR" BannerPadding 2>/dev/null) || BANNER_TEXT_PADDING=10
BANNER_SUBTITLE=$(defaults read "$DEFAULTS_DIR" BannerSubtitle 2>/dev/null) || BANNER_SUBTITLE=""
BANNER_TEXT_COLOR=$(defaults read "$DEFAULTS_DIR" TitleFontColor 2>/dev/null) || BANNER_TEXT_COLOR="white"

SUPPORT_DIR="${SUPPORT_DIR%/}"

if [[ "${SD_BANNER_IMAGE#/SupportFiles/}" != "$SD_BANNER_IMAGE" ]]; then
    SD_BANNER_IMAGE="${SUPPORT_DIR}/${SD_BANNER_IMAGE#/}"
elif [[ "${SD_BANNER_IMAGE:0:1}" != "/" ]]; then
    SD_BANNER_IMAGE="${SUPPORT_DIR}/${SD_BANNER_IMAGE}"
fi

# Log files location

LOG_FILE="${SUPPORT_DIR}/logs/${SCRIPT_NAME}.log"

# Display items (banner / icon)

SD_WINDOW_TITLE="Remove Apps"
OVERLAY_ICON="/System/Applications/App Store.app"
SD_ICON_FILE="SF=trash.fill, color=black, weight=light"

# Trigger installs for Images & icons

SUPPORT_FILE_INSTALL_POLICY="install_SymFiles"
DIALOG_INSTALL_POLICY="install_SwiftDialog"
JQ_FILE_INSTALL_POLICY="install_jq"

# Locations to search for removable applications
APPLICATION_SEARCH_PATHS=(
    "/Applications"
    "${USER_DIR}/Applications"
)

# The follow array lists the apps that the users are not allowed to remove.  
#If the apps show up in the list, they do not appear in the list of apps that can be deleted
NOT_ALLOWED_APPS=(
    "Company Portal" 
	"Falcon"
    "Jamf Connect"
	"Self Service"
	"Self Service+"
    "ZScaler"
    "App Uninstaller")

# This list contains approved folders that users are allowed to delete.
# Some applications install into subfolders beneath an application search location.
# Include only the folder name, not the full path.
ALLOWED_FOLDERS=(
	"Example Folder")

##################################################
#
# Passed in variables
# 
#################################################

# NOTE (Intune): $3 is the target volume in a pkg postinstall, so use the console user instead
JAMF_LOGGED_IN_USER="$LOGGED_IN_USER"
SD_FIRST_NAME="${(C)JAMF_LOGGED_IN_USER%%.*}"   

####################################################################################################
#
# Global Functions
#
####################################################################################################


function admin_user ()
{
    (( UID == 0 ))
}

function check_for_sudo ()
{
    if ! admin_user; then
        print -u2 -r -- "ERROR: This script must be run as root."
        return 1
    fi

    return 0
}

function create_log_directory ()
{
    # Ensure that the log directory and the log files exist. If they
    # do not then create them and set the permissions.
    #
    # RETURN: None

	# If the log directory doesn't exist - create it and set the permissions (using zsh parameter expansion to get directory)
    local LOG_DIR="${LOG_FILE%/*}"

    admin_user || return 0

    if [[ ! -d "$LOG_DIR" ]]; then
        mkdir -p "$LOG_DIR" || {print -u2 "ERROR: Unable to create log directory: ${LOG_DIR}"; return 1; }
    fi
    chmod 755 "$LOG_DIR" || {print -u2 "ERROR: Unable to set permissions on: ${LOG_DIR}"; return 1; }
    # If the log file does not exist - create it and set the permissions
    if [[ ! -f "$LOG_FILE" ]]; then
        touch "$LOG_FILE" || {print -u2 "ERROR: Unable to create log file: ${LOG_FILE}"; return 1;}
    fi

    chmod 640 "$LOG_FILE" || {print -u2 "ERROR: Unable to secure log file: ${LOG_FILE}"; return 1;}
    return 0
}

function logMe () 
{
    # Basic two pronged logging function that will log like this:
    #
    # 20231204 12:00:00: Some message here
    #
    # This function logs both to STDOUT/STDERR and a file
    # The log file is set by the $LOG_FILE variable.
    # if the user is an admin, it will write to the logfile, otherwise it will just echo to the screen
    #
    # RETURN: None
    if admin_user; then
        echo "$(/bin/date '+%Y-%m-%d %H:%M:%S'): ${1}" | /usr/bin/tee -a "${LOG_FILE}" >&2
    else
        echo "$(/bin/date '+%Y-%m-%d %H:%M:%S'): ${1}"
    fi
}

function check_swift_dialog_install ()
{
    local SD_VERSION

    logMe "Ensuring that SwiftDialog is installed..."

    if [[ ! -x "$SW_DIALOG" ]]; then
        logMe "SwiftDialog is missing. Attempting installation."

        if ! install_swift_dialog || [[ ! -x "$SW_DIALOG" ]]; then
            logMe "ERROR: SwiftDialog installation failed." >&2
            return 1
        fi
    fi

    if ! SD_VERSION=$("$SW_DIALOG" --version 2>/dev/null); then
        logMe "ERROR: Unable to determine SwiftDialog version." >&2
        return 1
    fi

    if [[ -z "$SD_VERSION" ]]; then
        logMe "ERROR: SwiftDialog returned an empty version." >&2
        return 1
    fi

    if ! is-at-least "$MIN_SD_REQUIRED_VERSION" "$SD_VERSION"; then
        logMe "SwiftDialog ${SD_VERSION} is outdated. Attempting update."

        if ! install_swift_dialog; then
            logMe "ERROR: SwiftDialog update failed." >&2
            return 1
        fi

        if ! SD_VERSION=$("$SW_DIALOG" --version 2>/dev/null); then
            logMe "ERROR: Unable to read SwiftDialog version after update." >&2
            return 1
        fi

        if ! is-at-least "$MIN_SD_REQUIRED_VERSION" "$SD_VERSION"; then
            logMe "ERROR: SwiftDialog remains below the required version." >&2
            return 1
        fi
    fi

    logMe "SwiftDialog version ${SD_VERSION} is available."
    return 0
}

function install_swift_dialog ()
{
    local JAMF_exit=0

    if [[ ! -x /usr/local/bin/jamf ]]; then
        logMe "ERROR: Jamf binary not found. Cannot install SwiftDialog."
        return 1
    fi

    /usr/local/bin/jamf policy -event "$DIALOG_INSTALL_POLICY"
    JAMF_exit=$?

    if (( JAMF_exit != 0 )); then
        logMe "ERROR: Jamf policy failed while installing SwiftDialog. Exit code: ${JAMF_exit}"
        return 1
    fi

    if [[ ! -x "$SW_DIALOG" ]]; then
        logMe "ERROR: SwiftDialog remains unavailable after the installation attempt."
        return 1
    fi

    return 0
}

function check_support_files ()
{
    if [[ -f "$SD_BANNER_IMAGE" ]]; then
        logMe "Banner image found: ${SD_BANNER_IMAGE}"
    else
        logMe "Banner image not found: ${SD_BANNER_IMAGE}"

        if [[ -x /usr/local/bin/jamf ]]; then
            logMe "Running support-file installation policy."

            if ! /usr/local/bin/jamf policy -event "$SUPPORT_FILE_INSTALL_POLICY"; then
                logMe "WARNING: Support-file installation policy failed."
            fi
        else
            logMe "WARNING: The local Jamf binary is unavailable. The support-file installation policy cannot be run."
        fi

        if [[ -f "$SD_BANNER_IMAGE" ]]; then
            logMe "Banner image successfully installed: ${SD_BANNER_IMAGE}"
        else
            logMe "WARNING: Banner image remains unavailable: ${SD_BANNER_IMAGE}"
        fi
    fi

    if ! command -v jq >/dev/null 2>&1; then
        logMe "jq is not installed."

        if [[ ! -x /usr/local/bin/jamf ]]; then
            logMe "ERROR: The local Jamf binary is unavailable, so jq cannot be installed."
            return 1
        fi

        logMe "Running jq installation policy."

        if ! /usr/local/bin/jamf policy -event "$JQ_FILE_INSTALL_POLICY"; then
            logMe "ERROR: jq installation policy failed."
            return 1
        fi
    fi

    if ! command -v jq >/dev/null 2>&1; then
        logMe "ERROR: jq remains unavailable after installation."
        return 1
    fi

    return 0
}

function create_infobox_message()
{
	################################
	#
	# Swift Dialog InfoBox message construct
	#
	################################

	SD_INFO_BOX_MSG="## System information ##<br>"
	SD_INFO_BOX_MSG+="${MAC_CPU}<br>"
	SD_INFO_BOX_MSG+="{serialnumber}<br>"
	SD_INFO_BOX_MSG+="${MAC_RAM} RAM<br>"
	SD_INFO_BOX_MSG+="${FREE_DISK_SPACE}GB free<br>"
	SD_INFO_BOX_MSG+="{osname} {osversion}<br>"
}

function cleanup_and_exit ()
{
    local exit_code="${1:-0}"

    trap - EXIT INT TERM

    [[ -n "${JSON_OPTIONS:-}" ]] && /bin/rm -f -- "$JSON_OPTIONS"
    [[ -n "${TMP_FILE_STORAGE:-}" ]] && /bin/rm -f -- "$TMP_FILE_STORAGE"

    exit "$exit_code"
}


####################################################################################################
#
# Functions
#
####################################################################################################

function validate_selected_items ()
{
    local selected_name
    local approved_path

    APPROVED_DELETE_PATHS=()

    for selected_name in "${SELECTED_ITEMS[@]}"; do
        approved_path=""

        if approved_path=$(resolve_approved_delete_path "$selected_name"); then
            APPROVED_DELETE_PATHS+=("$approved_path")
        else
            logMe "ERROR: Selection validation failed: ${selected_name}"
        fi
    done

    if (( ${#APPROVED_DELETE_PATHS[@]} == 0 )); then
        logMe "ERROR: No approved deletion paths remain after validation."
        return 1
    fi

    if (( ${#APPROVED_DELETE_PATHS[@]} != ${#SELECTED_ITEMS[@]} )); then
        logMe "ERROR: One or more selected items failed validation."
        return 1
    fi

    return 0
}

function build_file_list_array ()
{
    local search_path
    local app_path
    local app_name
    local folder_name
    local folder_path
    local -a discovered_items

    discovered_items=()
    FILES_LIST=()
    ITEM_PATHS=()

    for search_path in "${APPLICATION_SEARCH_PATHS[@]}"; do

        # Skip search locations that do not exist.
        if [[ ! -d "$search_path" ]]; then
            logMe "Application search path not found: ${search_path}"
            continue
        fi

        logMe "Searching for applications in: ${search_path}"

        for app_path in "${search_path}"/*.app(N/); do
            app_name="${app_path:t:r}"

            if array_contains "$app_name" "${NOT_ALLOWED_APPS[@]}"; then
                logMe "Protected application excluded: ${app_name}"
                continue
            fi

            if [[ -L "$app_path" ]]; then
                logMe "Symbolic link excluded: ${app_path}"
                continue
            fi

            # Avoid duplicate display names.
            if [[ -n "${ITEM_PATHS[$app_name]:-}" ]]; then
                logMe "Duplicate application name excluded: ${app_name} (${app_path})"
                continue
            fi

            discovered_items+=("$app_name")
            ITEM_PATHS[$app_name]="$app_path"
        done

        for folder_name in "${ALLOWED_FOLDERS[@]}"; do
            folder_path="${search_path}/${folder_name}"

            if [[ -d "$folder_path" && ! -L "$folder_path" ]]; then

                if [[ -n "${ITEM_PATHS[$folder_name]:-}" ]]; then
                    logMe "Duplicate folder name excluded: ${folder_name} (${folder_path})"
                    continue
                fi

                discovered_items+=("$folder_name")
                ITEM_PATHS[$folder_name]="$folder_path"
            fi
        done

    done

    if (( ${#discovered_items[@]} == 0 )); then
        logMe "No removable applications or approved folders were found."
        return 1
    fi

    FILES_LIST=("${(@on)discovered_items}")

    return 0
}

function construct_display_list ()
{
    local item
    local item_icon
    local item_json
    local checkbox_json=""

    local -a checkbox_items

    checkbox_items=()

    for item in "${FILES_LIST[@]}"; do
		item_icon=""

		if [[ -z "${ITEM_PATHS[$item]:-}" ]]; then
			logMe "WARNING: No approved path exists for item: ${item}"
			continue
		fi

		if [[ "${ITEM_PATHS[$item]}" == *.app ]]; then
			item_icon="${ITEM_PATHS[$item]}"
		elif array_contains "$item" "${ALLOWED_FOLDERS[@]}"; then
			item_icon="${ICON_FILES}/ApplicationsFolderIcon.icns"
		else
			logMe "WARNING: Skipping unavailable or unapproved item: ${item}"
			continue
		fi

        item_json=$(jq -n \
                --arg label "$item" \
                --arg icon "$item_icon" \
                '{
                    label: $label,
                    checked: false,
                    disabled: false,
                    icon: $icon
                }') || {
            logMe "ERROR: Unable to build JSON for ${item}"
            return 1
        }

        checkbox_items+=("$item_json")
    done

    if (( ${#checkbox_items[@]} == 0 )); then
        logMe "ERROR: No valid checkbox entries were generated."
        return 1
    fi

    checkbox_json=$(printf '%s\n' "${checkbox_items[@]}" | jq -s '.') || {
        logMe "ERROR: Unable to combine checkbox JSON."
        return 1
    }

    jq -n \
        --arg message "${SD_DIALOG_GREETING} ${SD_FIRST_NAME}. Select the apps and/or approved folders you want to remove. Apps can be installed again from Company Portal." \
        --arg bannertitle "$SD_WINDOW_TITLE" \
        --arg subtitle "$BANNER_SUBTITLE" \
        --arg titlefont "shadow=1, offset=${BANNER_TEXT_PADDING}, color=${BANNER_TEXT_COLOR:l}" \
        --arg icon "$SD_ICON_FILE" \
        --arg overlayicon "$OVERLAY_ICON" \
        --arg bannerimage "$SD_BANNER_IMAGE" \
        --arg helpmessage "Select the apps or approved folders you want to remove.<br>Apps can be installed again from Company Portal." \
        --arg infobox "$SD_INFO_BOX_MSG" \
        --argjson checkbox "$checkbox_json" \
        '{
            message: $message,
            messageposition: "top",
            bannertitle: $bannertitle,
            subtitle: $subtitle,
            titlefont: $titlefont,
            icon: $icon,
            overlayicon: $overlayicon,
            bannerimage: $bannerimage,
            helpmessage: $helpmessage,
            width: 920,
            height: 750,
            moveable: true,
            ontop: true,
            buttonstyle: "center",
            infobox: $infobox,
            quitkey: "0",
            button1text: "Next",
            button2text: "Cancel",
            checkboxstyle: {
                style: "switch",
                size: "regular"
            },
            checkbox: $checkbox
        }' > "$JSON_OPTIONS" || {
            logMe "ERROR: Unable to write SwiftDialog JSON."
            return 1
        }

    if ! jq empty "$JSON_OPTIONS" >/dev/null 2>&1; then
        logMe "ERROR: Generated SwiftDialog JSON failed validation."
        return 1
    fi

    return 0
}

function choose_files_to_delete ()
{
    local dialog_output=""
    local dialog_error=""
    local dialog_error_file=""
    local return_code=0
    local selected_name

    SELECTED_ITEMS=()

    dialog_error_file=$(mktemp "/var/tmp/${SCRIPT_NAME}.dialog-error.XXXXXX") || {
        logMe "ERROR: Unable to create SwiftDialog error file."
        return 1
    }

    dialog_output=$("$SW_DIALOG" --jsonfile "$JSON_OPTIONS" --json 2>"$dialog_error_file")
    return_code=$?

    dialog_error=$(<"$dialog_error_file")
    /bin/rm -f -- "$dialog_error_file"

    case "$return_code" in
        0)
            ;;

        2|10)
            logMe "User cancelled application selection."
            return 2
            ;;

        *)
            logMe "ERROR: Selection dialog exited with code ${return_code}."

            if [[ -n "$dialog_error" ]]; then
                logMe "SwiftDialog error: ${dialog_error}"
            fi

            return 1
            ;;
    esac

    print -r -- "$dialog_output" > "$TMP_FILE_STORAGE"

    if ! jq empty "$TMP_FILE_STORAGE" >/dev/null 2>&1; then
        logMe "ERROR: SwiftDialog returned invalid JSON."
        logMe "SwiftDialog output: ${dialog_output}"
        return 1
    fi

    while IFS= read -r selected_name; do
        [[ -n "$selected_name" ]] &&
            SELECTED_ITEMS+=("$selected_name")
    done < <(jq -r 'to_entries[]| select(.value == true) | .key' "$TMP_FILE_STORAGE")

    if (( ${#SELECTED_ITEMS[@]} == 0 )); then
        logMe "No applications or folders were selected."
        return 3
    fi

    logMe "User selected ${#SELECTED_ITEMS[@]} item(s)."

    return 0
}

function build_confirmation_message ()
{
    local path

    CONFIRMATION_MESSAGE="The following items will be permanently removed:<br><br>"

    for path in "${APPROVED_DELETE_PATHS[@]}"; do
        CONFIRMATION_MESSAGE+="* ${path}<br>"
    done

    CONFIRMATION_MESSAGE+="<br>This cannot be undone."
    return 0
}

function path_is_within_search_locations ()
{
    local candidate_path="$1"
    local search_path

    [[ -n "$candidate_path" ]] || return 1

    for search_path in "${APPLICATION_SEARCH_PATHS[@]}"; do
        search_path="${search_path%/}"

        if [[ "$candidate_path" == "${search_path}/"* ]]; then
            return 0
        fi
    done

    return 1
}

function delete_files ()
{
    local delete_path

    DELETED_ITEMS=()
    FAILED_ITEMS=()

    for delete_path in "${APPROVED_DELETE_PATHS[@]}"; do

        [[ -n "$delete_path" ]] || continue

        # Validate that the path is beneath one of our approved search roots.
        if ! path_is_within_search_locations "$delete_path"; then
            logMe "ERROR: Rejected deletion path outside approved application locations: ${delete_path}"
            FAILED_ITEMS+=("$delete_path")
            continue
        fi

        # Never allow one of the search roots itself to be deleted.
        if array_contains "${delete_path%/}" "${APPLICATION_SEARCH_PATHS[@]}"; then
            logMe "ERROR: Refusing to remove application search directory: ${delete_path}"
            FAILED_ITEMS+=("$delete_path")
            continue
        fi

        if [[ -L "$delete_path" ]]; then
            logMe "ERROR: Refusing to remove symbolic link: ${delete_path}"
            FAILED_ITEMS+=("$delete_path")
            continue
        fi

        if [[ ! -e "$delete_path" ]]; then
            logMe "ERROR: Selected path no longer exists: ${delete_path}"
            FAILED_ITEMS+=("$delete_path")
            continue
        fi

        logMe "Attempting removal: ${delete_path}"

        if /bin/rm -rf -- "$delete_path"; then

            if [[ ! -e "$delete_path" ]]; then
                DELETED_ITEMS+=("$delete_path")
                logMe "Removal verified: ${delete_path}"
            else
                FAILED_ITEMS+=("$delete_path")
                logMe "ERROR: Path remains after removal: ${delete_path}"
            fi

        else
            FAILED_ITEMS+=("$delete_path")
            logMe "ERROR: Removal failed: ${delete_path}"
        fi

    done

    (( ${#FAILED_ITEMS[@]} == 0 ))
}

function show_final_delete_prompt ()
{
    local return_code=0
    local -a main_dialog_body

    main_dialog_body=(
        --message "$CONFIRMATION_MESSAGE"
        --icon "$SD_ICON_FILE"
        --overlayicon warning
        --width 920
        --height 520
        --bannerimage "$SD_BANNER_IMAGE"
        --bannertitle "$SD_WINDOW_TITLE"
        --subtitle "$BANNER_SUBTITLE"
        --titlefont "shadow=1, offset=${BANNER_TEXT_PADDING}, color=${BANNER_TEXT_COLOR:l}"
        --button1text "Remove"
        --button2text "Cancel"
        --buttonstyle center
        --ontop
        --quitkey 0
    )

    "$SW_DIALOG" "${main_dialog_body[@]}" 2>/dev/null
    return_code=$?

    case "$return_code" in
        0)
            logMe "User confirmed deletion."
            return 0
            ;;
        2|10)
            logMe "User cancelled deletion."
            return 2
            ;;
        *)
            logMe "ERROR: Confirmation dialog exited with code ${return_code}."
            return 1
            ;;
    esac
}

function build_completion_message ()
{
    local path

    COMPLETION_MESSAGE=""

    if (( ${#DELETED_ITEMS[@]} > 0 )); then
        COMPLETION_MESSAGE+="## Removed<br><br>"

        for path in "${DELETED_ITEMS[@]}"; do
            COMPLETION_MESSAGE+="* ${path}<br>"
        done
    fi

    if (( ${#FAILED_ITEMS[@]} > 0 )); then
        COMPLETION_MESSAGE+="<br>## Could not be removed<br><br>"

        for path in "${FAILED_ITEMS[@]}"; do
            COMPLETION_MESSAGE+="* ${path}<br>"
        done

        COMPLETION_MESSAGE+="<br>See ${LOG_FILE} for more information."
    fi

    return 0
}

function show_completed_prompt ()
{
    local return_code=0
    local completion_icon=""
    local -a main_dialog_body

    if (( ${#FAILED_ITEMS[@]} == 0 )); then
        completion_icon="SF=checkmark.circle.fill,color=auto,weight=light,bgcolor=none"
    else
        completion_icon="SF=exclamationmark.triangle.fill,color=orange,weight=light,bgcolor=none"
    fi

    main_dialog_body=(
        --message "$COMPLETION_MESSAGE"
        --ontop
        --icon "$SD_ICON_FILE"
        --bannerimage "$SD_BANNER_IMAGE"
        --bannertitle "$SD_WINDOW_TITLE"
        --subtitle "$BANNER_SUBTITLE"
        --titlefont "shadow=1, offset=${BANNER_TEXT_PADDING}, color=${BANNER_TEXT_COLOR:l}"
        --overlayicon "$completion_icon"
        --width 920
        --height 560
        --quitkey 0
        --buttonstyle center
        --button1text "OK"
        --button2text "Run again"
    )

    "$SW_DIALOG" "${main_dialog_body[@]}" 2>/dev/null
    return_code=$?

    case "$return_code" in
        0|10)
            return 0
            ;;
        2)
            return 2
            ;;
        *)
            logMe "ERROR: Completion dialog exited with code ${return_code}."
            return 1
            ;;
    esac
}

function array_contains ()
{
    local needle="$1"
    shift

    local item

    for item in "$@"; do
        [[ "$item" == "$needle" ]] && return 0
    done

    return 1
}

function resolve_approved_delete_path ()
{
    local name="$1"
    local path=""

    [[ -n "$name" ]] || return 1

    if ! array_contains "$name" "${FILES_LIST[@]}"; then
        logMe "ERROR: Rejected unapproved selection: ${name}"
        return 1
    fi

    if array_contains "$name" "${NOT_ALLOWED_APPS[@]}"; then
        logMe "ERROR: Rejected protected application: ${name}"
        return 1
    fi

    path="${ITEM_PATHS[$name]:-}"

    if [[ -z "$path" ]]; then
        logMe "ERROR: No approved deletion path for: ${name}"
        return 1
    fi

    if [[ ! -e "$path" ]]; then
        logMe "ERROR: Approved deletion path no longer exists: ${path}"
        return 1
    fi

    if [[ -L "$path" ]]; then
        logMe "ERROR: Refusing symbolic link: ${path}"
        return 1
    fi

    print -r -- "$path"
}

#############################
#
# Start of Main Script
#
#############################

autoload 'is-at-least'

typeset -a FILES_LIST
typeset -A ITEM_PATHS
typeset -a SELECTED_ITEMS
typeset -a DELETED_ITEMS
typeset -a FAILED_ITEMS
typeset CONFIRMATION_MESSAGE=""
typeset -a APPROVED_DELETE_PATHS


if ! check_for_sudo; then
    exit 1
fi

if ! create_log_directory; then
    print -u2 -r -- "ERROR: Unable to initialize logging."
    exit 1
fi

if ! check_swift_dialog_install; then
    logMe "ERROR: Unable to continue without a supported SwiftDialog installation."
    exit 1
fi

if ! check_support_files; then
    logMe "ERROR: Required support files or utilities are unavailable."
    exit 1
fi
create_infobox_message

while true; do
    FILES_LIST=()
    ITEM_PATHS=()
    SELECTED_ITEMS=()
    APPROVED_DELETE_PATHS=()
    DELETED_ITEMS=()
    FAILED_ITEMS=()
    CONFIRMATION_MESSAGE=""

    if ! build_file_list_array; then
        logMe "No removable applications or approved folders are available."
        cleanup_and_exit 0
    fi

    if ! construct_display_list; then
        logMe "ERROR: Unable to construct the item selection list."
        cleanup_and_exit 1
    fi

    choose_files_to_delete
    selection_status=$?

    case "$selection_status" in
        0)
            ;;
        2)
            cleanup_and_exit 0
            ;;
        3)
            logMe "Redisplaying selection because no items were selected."
            continue
            ;;
        *)
            cleanup_and_exit 1
            ;;
    esac

    if ! validate_selected_items; then
        logMe "ERROR: Selected-item validation failed."
        cleanup_and_exit 1
    fi

    build_confirmation_message

    show_final_delete_prompt
    confirmation_status=$?

    case "$confirmation_status" in
        0)
            ;;
        2)
            logMe "Returning to the selection screen."
            continue
            ;;
        *)
            cleanup_and_exit 1
            ;;
    esac

    delete_files
    deletion_status=$?

    build_completion_message

    show_completed_prompt
    completion_status=$?

    case "$completion_status" in
        0)
            if (( deletion_status == 0 )); then
                cleanup_and_exit 0
            else
                cleanup_and_exit 1
            fi
            ;;
        2)
            logMe "User selected Run Again."
            continue
            ;;
        *)
            cleanup_and_exit 1
            ;;
    esac
done
cleanup_and_exit
AVI_APPDELETE_EOF

# --- Bannerbild ---------------------------------------------------------------
b64dec > "$BASE/SD_BannerImage.png" <<'AVI_BANNER_EOF'
iVBORw0KGgoAAAANSUhEUgAABqQAAAEsCAIAAAAq9kVUAAAWfmNhQlgAABZ+anVtYgAAAB5qdW1k
YzJwYQARABCAAACqADibcQNjMnBhAAAAFlhqdW1iAAAAR2p1bWRjMm1hABEAEIAAAKoAOJtxA3Vy
bjpjMnBhOjQ2MmQwNjEyLWIyZGEtNDRlNi04ZmQ3LTgzMTRlMjEwN2JlYwAAAAOTanVtYgAAAClq
dW1kYzJhcwARABCAAACqADibcQNjMnBhLmFzc2VydGlvbnMAAAAAuGp1bWIAAABEanVtZGNib3IA
EQAQgAAAqgA4m3ETYzJwYS5pbmdyZWRpZW50LnYzAAAAABhjMnNoKmzgHIh+H3jAczrTNGanPQAA
AGxjYm9yo2lkYzpmb3JtYXRpaW1hZ2UvcG5namluc3RhbmNlSUR4LHhtcDppaWQ6NWE0YjZjNjAt
YzBhNy00ZjE3LWEyN2EtN2UyYTQyNzM0ZWZkbHJlbGF0aW9uc2hpcGhwYXJlbnRPZgAAAeJqdW1i
AAAAQWp1bWRjYm9yABEAEIAAAKoAOJtxE2MycGEuYWN0aW9ucy52MgAAAAAYYzJzaH0x5maVHouP
eNdh2e5pbiUAAAGZY2JvcqJnYWN0aW9uc4KiZmFjdGlvbmtjMnBhLm9wZW5lZGpwYXJhbWV0ZXJz
oWtpbmdyZWRpZW50c4GiY3VybHgtc2VsZiNqdW1iZj1jMnBhLmFzc2VydGlvbnMvYzJwYS5pbmdy
ZWRpZW50LnYzZGhhc2hYIM0B2oPd1YvtGIrxuWxJq+cpmumSqG6E1v+w5oAV/JYqpGZhY3Rpb254
HWNvbS5hbnRocm9waWMuY2xhdWRlLnByb3ZpZGVkanBhcmFtZXRlcnOheB9jb20uYW50aHJvcGlj
Lm9yaWdpbi1jb25maWRlbmNlZ3Vua25vd25rZGVzY3JpcHRpb254ZkNsYXVkZSBwcm92aWRlZCB0
aGlzIGZpbGUgYXQgdGhlIHJlcXVlc3Qgb2YgYSB1c2VyIGFuZCBtYXkgaGF2ZSBjcmVhdGVkIG9y
IG1vZGlmaWVkIHRoZSBmaWxlIGNvbnRlbnRzLm1zb2Z0d2FyZUFnZW50oWRuYW1lZkNsYXVkZXJh
bGxBY3Rpb25zSW5jbHVkZWT1AAAAyGp1bWIAAABAanVtZGNib3IAEQAQgAAAqgA4m3ETYzJwYS5o
YXNoLmRhdGEAAAAAGGMyc2jloUADFQNHukJNn/EgqpKKAAAAgGNib3KlY2FsZ2ZzaGEyNTZjcGFk
TQAAAAAAAAAAAAAAAABkaGFzaFgg5XzSMGmwQ805L0DSk46BL2SzH11/XusWheNEPfWzuyNkbmFt
ZW5qdW1iZiBtYW5pZmVzdGpleGNsdXNpb25zgaJlc3RhcnQYIWZsZW5ndGgZFooAAAI+anVtYgAA
ACdqdW1kYzJjbAARABCAAACqADibcQNjMnBhLmNsYWltLnYyAAAAAg9jYm9ypWNhbGdmc2hhMjU2
aXNpZ25hdHVyZXhNc2VsZiNqdW1iZj0vYzJwYS91cm46YzJwYTo0NjJkMDYxMi1iMmRhLTQ0ZTYt
OGZkNy04MzE0ZTIxMDdiZWMvYzJwYS5zaWduYXR1cmVqaW5zdGFuY2VJRHgseG1wOmlpZDpiMTVj
ZTc3Ni0wZjNkLTQwYTAtOGY3NC0xMmJmYzI1NmNmYmVyY3JlYXRlZF9hc3NlcnRpb25zg6JjdXJs
eC1zZWxmI2p1bWJmPWMycGEuYXNzZXJ0aW9ucy9jMnBhLmluZ3JlZGllbnQudjNkaGFzaFggzQHa
g93Vi+0YivG5bEmr5yma6ZKoboTW/7DmgBX8liqiY3VybHgqc2VsZiNqdW1iZj1jMnBhLmFzc2Vy
dGlvbnMvYzJwYS5hY3Rpb25zLnYyZGhhc2hYIC1STdr+bT9bX6eSTxYAMMgeYCVQHSF9nheFD+of
j2SIomN1cmx4KXNlbGYjanVtYmY9YzJwYS5hc3NlcnRpb25zL2MycGEuaGFzaC5kYXRhZGhhc2hY
IJalndWBpaH6GHdlY1U8w0P+ZR+MXeCTYOwuRc+/T8VFdGNsYWltX2dlbmVyYXRvcl9pbmZvo2Ru
YW1lb0FudGhyb3BpYyBGaWxlc2d2ZXJzaW9uZTEuMC4wa3NwZWNWZXJzaW9uZTIuNC4wAAAQOGp1
bWIAAAAoanVtZGMyY3MAEQAQgAAAqgA4m3EDYzJwYS5zaWduYXR1cmUAAAAQCGNib3LShFkCEqIB
JhghWQIKMIICBjCCAY2gAwIBAgIUQOWgCu7COdC+uIP6BkIFPWdVEwAwCgYIKoZIzj0EAwMwSTEX
MBUGA1UEChMOQW50aHJvcGljLCBQQkMxLjAsBgNVBAMTJUFudGhyb3BpYyBDb250ZW50IENyZWRl
bnRpYWxzIFJvb3QgQ0EwHhcNMjYwODA3MTg0MzU2WhcNMjgwODA2MTk0MzU2WjBEMRcwFQYDVQQK
Ew5BbnRocm9waWMsIFBCQzEpMCcGA1UEAxMgQW50aHJvcGljIENsYXVkZSBDb250ZW50IFNpZ25p
bmcwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASYegpry1AYBRTVNL1CpTlbROnY3dey+UrsF9C3
phYrATN3ZHf93Mo8RQN0KOUuOn19P4oWNFWe5n2/She9N7eTo1gwVjAOBgNVHQ8BAf8EBAMCB4Aw
FQYDVR0lBA4wDAYKKwYBBAGD6F4CATAMBgNVHRMBAf8EAjAAMB8GA1UdIwQYMBaAFM5R4gSBTmRb
I/jjxM+aPpzB11zCMAoGCCqGSM49BAMDA2cAMGQCMDFzHRSeAXrSy1WOzkbhPZ6Km2wGTmZ/2gK1
8k8BQGXyqz88Rdrz6CTX9flAnYNVxgIwcF9c3fVhqmJKpi+UhasNUMko69cyX6STPfta3Q8EjyzD
jzoyrol46FP6VFHhvUcJoWNwYWRZDZ4AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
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
AVI_BANNER_EOF

# --- Root helper (runs as root via sudo) ------------------------------------------
mkdir -p "$HELPER_DIR"
chown root:wheel "$HELPER_DIR"
chmod 755 "$HELPER_DIR"

cat > "$RUNNER" <<'AVI_RUNNER_EOF'
#!/bin/bash
# Runs as root via sudo (the rule is in /etc/sudoers.d/appuninstaller).
# Started from the user's own session (the shortcut app), so the root process
# inherits the user's desktop session and can show windows.
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin"

BASE="/Library/Application Support/AppUninstaller"
SCRIPT="$BASE/AppDelete.sh"
LOG="$BASE/logs/runner.log"
APPLOG="$BASE/logs/AppDelete.log"

mkdir -p "$BASE/logs"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "$LOG"; }

if [[ $EUID -ne 0 ]]; then
    echo "Must be run as root (via sudo)."
    exit 1
fi

# Do not start a second instance
if pgrep -f "/bin/zsh .*AppUninstaller/AppDelete.sh" >/dev/null; then
    log "App Uninstaller is already running."
    exit 0
fi

USER_NAME="${SUDO_USER:-}"
[[ -n "$USER_NAME" && "$USER_NAME" != "root" ]] || USER_NAME=$(stat -f%Su /dev/console 2>/dev/null)
log "Starting for ${USER_NAME:-unknown} (uid=$(id -u), session=$(launchctl managername 2>&1))"

# Start the script directly. Everything it writes is saved in this log.
/bin/zsh "$SCRIPT" </dev/null >> "$LOG" 2>&1
RC=$?
log "Done (exit code $RC)"

if [[ $RC -ne 0 ]]; then
    log "--- End of AppDelete.log:"
    tail -n 15 "$APPLOG" 2>/dev/null | sed 's/^/    /' >> "$LOG"
fi

# Make the log readable by the user and make a log copy (if enabled)
chmod 644 "$APPLOG" 2>/dev/null
"$BASE/MakeLogCopy.sh" "$USER_NAME"
exit 0
AVI_RUNNER_EOF

# --- sudoers rule: allow exactly this helper, without arguments ---------------------------
install_sudoers() {
    local tmp out
    tmp=$(mktemp /private/tmp/avi-sudoers.XXXXXX) || return 1
    cat > "$tmp" <<'AVI_SUDOERS_EOF'
# App Uninstaller: allows users to run exactly this command as root (without arguments).
ALL ALL=(root) NOPASSWD: /Library/PrivilegedHelperTools/local.appuninstaller-run ""
AVI_SUDOERS_EOF
    chown root:wheel "$tmp"; chmod 440 "$tmp"   # visudo checks owner and permissions
    if ! out=$(/usr/sbin/visudo -cf "$tmp" 2>&1); then
        log "ERROR: the sudoers rule was not accepted by visudo: $out"
        rm -f "$tmp"
        return 1
    fi
    cp "$tmp" "$SUDOERS" && chown root:wheel "$SUDOERS" && chmod 440 "$SUDOERS"
    rm -f "$tmp"
    # Verify the final result. Never leave a broken sudoers file behind.
    if ! out=$(/usr/sbin/visudo -cf "$SUDOERS" 2>&1); then
        log "ERROR: installed sudoers file is invalid, removing it: $out"
        rm -f "$SUDOERS"
        return 1
    fi
    log "sudoers rule installed."
    return 0
}

# --- Log copy (runs as root or as the user) -------------------------
cat > "$BASE/MakeLogCopy.sh" <<'AVI_COPYLOG_EOF'
#!/bin/bash
# Collects the logs in AppUninstaller-log.txt on the user's Desktop.
# Runs as root (pass the user as an argument, otherwise the logged-in user) or as the user.
# If the Desktop cannot be written to (macOS protection) the copy ends up in ~/Library/Logs.
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin"

BASE="/Library/Application Support/AppUninstaller"
COPY_LOGS_TO_DESKTOP="false"
[[ -f "$BASE/settings.conf" ]] && . "$BASE/settings.conf"

IS_ROOT=0; [[ $EUID -eq 0 ]] && IS_ROOT=1
if [[ $IS_ROOT -eq 1 ]]; then
    USER_NAME="${1:-$(stat -f%Su /dev/console 2>/dev/null)}"
else
    USER_NAME="$(id -un)"
fi
[[ -n "$USER_NAME" && "$USER_NAME" != "root" && "$USER_NAME" != "loginwindow" ]] || exit 0

HOME_DIR=$(dscl . -read "/Users/$USER_NAME" NFSHomeDirectory 2>/dev/null | sed 's/^NFSHomeDirectory: //')
[[ -d "$HOME_DIR" ]] || exit 0

if [[ "$COPY_LOGS_TO_DESKTOP" != "true" ]]; then
    # Disabled: remove a copy created earlier (only if it is our own file)
    OLD="$HOME_DIR/Desktop/AppUninstaller-log.txt"
    if [[ -f "$OLD" ]] && head -1 "$OLD" 2>/dev/null | grep -q "^App Uninstaller logs"; then
        rm -f "$OLD"
    fi
    exit 0
fi

note() {
    local m
    m="$(date '+%Y-%m-%d %H:%M:%S') Log copy: $1"
    if [[ $IS_ROOT -eq 1 ]]; then
        echo "$m" >> "$BASE/logs/runner.log"
    else
        echo "$m" >> "$HOME_DIR/Library/Logs/AppUninstaller-shortcut.log" 2>/dev/null
    fi
}

TMP=$(mktemp /private/tmp/avi-report.XXXXXX) || exit 0
{
    echo "App Uninstaller logs"
    echo "Created: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "macOS: $(sw_vers -productVersion 2>/dev/null) ($(uname -m))"
    echo "User: $USER_NAME"
    echo "Installed version: $(cat "$BASE/.installed-version" 2>/dev/null || echo unknown)"
    if [[ -x /usr/local/bin/dialog ]]; then
        echo "SwiftDialog: $(/usr/local/bin/dialog --version 2>&1 | head -1)"
    else
        echo "SwiftDialog: MISSING"
    fi
    echo "jq: $(command -v jq || echo MISSING)"
    for f in "$BASE/logs/runner.log" "$BASE/logs/AppDelete.log" "$BASE/logs/install.log" \
             "$HOME_DIR/Library/Logs/AppUninstaller-start.log" \
             "$HOME_DIR/Library/Logs/AppUninstaller-shortcut.log"; do
        echo
        echo "=================== ${f##*/} (last 100 lines) ==================="
        if [[ -r "$f" ]]; then
            tail -n 100 "$f"
        elif [[ -e "$f" ]]; then
            echo "(exists but cannot be read without administrator rights)"
        else
            echo "(missing)"
        fi
    done
} > "$TMP" 2>&1
chmod 644 "$TMP"

DEST="$HOME_DIR/Desktop/AppUninstaller-log.txt"
FALLBACK="$HOME_DIR/Library/Logs/AppUninstaller-log.txt"
if [[ $IS_ROOT -eq 1 ]]; then
    if cp "$TMP" "$DEST" 2>/dev/null && chown "$USER_NAME" "$DEST" 2>/dev/null; then
        note "saved on the Desktop ($DEST)"
    elif sudo -u "$USER_NAME" /bin/cp "$TMP" "$DEST" 2>/dev/null; then
        note "saved on the Desktop ($DEST)"
    elif cp "$TMP" "$FALLBACK" 2>/dev/null && chown "$USER_NAME" "$FALLBACK" 2>/dev/null; then
        note "could not write to the Desktop, saved in $FALLBACK"
    else
        note "could not save a copy"
    fi
else
    if cp "$TMP" "$DEST" 2>/dev/null; then
        note "saved on the Desktop ($DEST)"
    elif cp "$TMP" "$FALLBACK" 2>/dev/null; then
        note "could not write to the Desktop, saved in $FALLBACK"
    else
        note "could not save a copy"
    fi
fi
rm -f "$TMP"
exit 0
AVI_COPYLOG_EOF

# --- Shortcut script (runs as the user at login) -------------------------
cat > "$BASE/AddShortcut.sh" <<'AVI_SHORTCUT_EOF'
#!/bin/bash
# Run as the logged-in user by a LaunchAgent.
#  Without arguments (at login): puts a shortcut on the Desktop if it is missing.
#  With --check (every 15 minutes): same check, but silent if everything is fine.
#  Fallback if macOS blocks the Desktop: the shortcut is placed in the Dock.
export PATH="/usr/bin:/bin:/usr/sbin:/sbin"
MODE="${1:-login}"

APP="/Applications/App Uninstaller.app"
TARGET="$HOME/Desktop/App Uninstaller.app"
LOG_DIR="$HOME/Library/Logs"
LOG="$LOG_DIR/AppUninstaller-shortcut.log"
mkdir -p "$LOG_DIR"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "$LOG"; }

[[ -d "$APP" ]] || { [[ "$MODE" == "--check" ]] || log "The app does not exist, aborting."; exit 0; }

ensure_shortcut() {
    local quiet="${1:-}" err dock_apps

    if [[ -e "$TARGET" ]]; then
        if [[ -d "$TARGET" ]] \
           && cmp -s "$APP/Contents/MacOS/launcher" "$TARGET/Contents/MacOS/launcher" \
           && cmp -s "$APP/Contents/Info.plist" "$TARGET/Contents/Info.plist"; then
            [[ "$quiet" == "quiet" ]] || log "The shortcut already exists on the Desktop."
            return 0
        fi
        log "The Desktop shortcut is incomplete or outdated, recreating it."
        rm -rf "$TARGET"
    fi

    if err=$(/usr/bin/ditto "$APP" "$TARGET" 2>&1); then
        log "Shortcut created on the Desktop."
        return 0
    fi

    # The Desktop could not be used (macOS protection?): use the Dock instead
    dock_apps=$(defaults read com.apple.dock persistent-apps 2>/dev/null) || {
        [[ "$quiet" == "quiet" ]] || log "The Dock is not configured yet, will try again later."
        return 0
    }
    if echo "$dock_apps" | grep -q -E "App( |%20)Uninstaller.app"; then
        [[ "$quiet" == "quiet" ]] || log "The shortcut already exists in the Dock."
        return 0
    fi
    log "Could not create the shortcut on the Desktop ($err). Adding it to the Dock instead."
    defaults write com.apple.dock persistent-apps -array-add \
    '<dict><key>tile-data</key><dict><key>file-data</key><dict><key>_CFURLString</key><string>/Applications/App Uninstaller.app</string><key>_CFURLStringType</key><integer>0</integer></dict></dict></dict>' \
      && killall Dock 2>/dev/null
    log "Shortcut added to the Dock."
}

trim_log() {
    local n
    n=$(wc -l < "$LOG" 2>/dev/null || echo 0)
    if (( n > 1000 )); then
        tail -n 500 "$LOG" > "$LOG.tmp" 2>/dev/null && mv "$LOG.tmp" "$LOG"
    fi
}

if [[ "$MODE" == "--check" ]]; then
    ensure_shortcut quiet
else
    ensure_shortcut
    [[ -x "/Library/Application Support/AppUninstaller/MakeLogCopy.sh" ]] && "/Library/Application Support/AppUninstaller/MakeLogCopy.sh"
fi
trim_log
exit 0
AVI_SHORTCUT_EOF

# --- LaunchAgent -----------------------------------------------------------------------
cat > "$AGENT" <<'AVI_AGENT_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>local.appuninstaller.shortcut</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>/Library/Application Support/AppUninstaller/AddShortcut.sh</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict>
</plist>
AVI_AGENT_EOF

cat > "$AGENT_CHECK" <<'AVI_AGENT_CHECK_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>local.appuninstaller.shortcutcheck</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>/Library/Application Support/AppUninstaller/AddShortcut.sh</string>
        <string>--check</string>
    </array>
    <key>StartInterval</key><integer>900</integer>
    <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict>
</plist>
AVI_AGENT_CHECK_EOF

# --- Launcher app ------------------------------------------------------------
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<'AVI_INFO_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>App Uninstaller</string>
    <key>CFBundleDisplayName</key><string>App Uninstaller</string>
    <key>CFBundleIdentifier</key><string>local.appuninstaller.launcher</string>
    <key>CFBundleExecutable</key><string>launcher</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>2.0</string>
    <key>CFBundleVersion</key><string>2</string>
    <key>LSMinimumSystemVersion</key><string>12.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
AVI_INFO_EOF

cat > "$APP/Contents/MacOS/launcher" <<'AVI_LAUNCHER_EOF'
#!/bin/bash
# Starts the uninstall tool as root via the sudo rule.
# If that fails (e.g. the sudo rule is missing) a log copy is made.
LOG_DIR="$HOME/Library/Logs"
LOG="$LOG_DIR/AppUninstaller-start.log"
RUNNER="/Library/PrivilegedHelperTools/local.appuninstaller-run"
COPYTOOL="/Library/Application Support/AppUninstaller/MakeLogCopy.sh"
mkdir -p "$LOG_DIR"
echo "$(date '+%Y-%m-%d %H:%M:%S') Starting the uninstall tool" >> "$LOG"
(
    /usr/bin/sudo -n "$RUNNER" >> "$LOG" 2>&1
    RC=$?
    echo "$(date '+%Y-%m-%d %H:%M:%S') sudo/helper returned $RC" >> "$LOG"
    if [[ $RC -ne 0 && -x "$COPYTOOL" ]]; then
        "$COPYTOOL"
    fi
) >/dev/null 2>&1 &
exit 0
AVI_LAUNCHER_EOF
chmod 755 "$APP/Contents/MacOS/launcher"

# Icon: PNG -> .icns
WORK=$(mktemp -d)
b64dec > "$WORK/icon.png" <<'AVI_ICON_EOF'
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
AVI_ICON_EOF
ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
    sips -z $s $s "$WORK/icon.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null 2>&1
    sips -z $((s*2)) $((s*2)) "$WORK/icon.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null 2>&1
done
if iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns" 2>>"$LOG"; then
    log "Icon created."
else
    log "WARNING: could not create the icon, the app gets the default icon."
fi
rm -rf "$WORK"

# Sign the app ad hoc
codesign --force --deep --sign - "$APP" >>"$LOG" 2>&1 || log "WARNING: codesign failed."

# --- Permissions ------------------------------------------------------------------
xattr -c "$AGENT" "$AGENT_CHECK" "$RUNNER" 2>/dev/null
chown -R root:wheel "$APP"
chmod -R go-w "$APP"
chown root:wheel "$AGENT" "$AGENT_CHECK" "$RUNNER" "$BASE/AppDelete.sh" "$BASE/AddShortcut.sh" "$BASE/MakeLogCopy.sh" "$BASE/SD_BannerImage.png"
chmod 644 "$AGENT" "$AGENT_CHECK" "$BASE/SD_BannerImage.png"
chmod 755 "$RUNNER" "$BASE/AppDelete.sh" "$BASE/AddShortcut.sh" "$BASE/MakeLogCopy.sh"

# --- Activate the sudoers rule ---------------------------------------------------------------
if install_sudoers; then
    SUDO_OK=1
else
    SUDO_OK=0
    log "ERROR: could not install the sudoers rule, so the shortcut cannot start the tool."
fi

# --- Start the shortcut agent for the logged-in user -----------------------------------------
if [[ -n "$CONSOLE_UID" ]]; then
    if out=$(launchctl bootstrap "gui/$CONSOLE_UID" "$AGENT" 2>&1); then
        log "Shortcut agent started for $CONSOLE_USER."
    else
        log "Shortcut agent for $CONSOLE_USER: $out (starts at next login)."
    fi
    if out=$(launchctl bootstrap "gui/$CONSOLE_UID" "$AGENT_CHECK" 2>&1); then
        log "Shortcut check every 15 minutes started for $CONSOLE_USER."
    else
        log "Check agent for $CONSOLE_USER: $out (starts at next login)."
    fi
else
    log "No user logged in, the shortcut will be created at next login."
fi

# --- SwiftDialog -----------------------------------------------------------------------------
sd_version() { [[ -x /usr/local/bin/dialog ]] && /usr/local/bin/dialog --version 2>/dev/null | head -1; }
version_ge() { [[ -n "$1" && "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]; }
swiftdialog_ok() { version_ge "$(sd_version)" "$SWIFTDIALOG_MIN_VERSION"; }

install_swiftdialog() {
    if [[ "$INSTALL_SWIFTDIALOG" != "true" ]]; then
        if swiftdialog_ok; then
            log "SwiftDialog $(sd_version) is present (deployed separately)."
        else
            log "NOTE: SwiftDialog ${SWIFTDIALOG_MIN_VERSION} or later is currently missing (found: '$(sd_version)'). It must be deployed separately via Intune, otherwise the tool will not start."
        fi
        return 0
    fi
    if swiftdialog_ok; then
        log "SwiftDialog $(sd_version) is already installed."
        return 0
    fi
    log "SwiftDialog is missing or too old (found: '$(sd_version)', requires $SWIFTDIALOG_MIN_VERSION). Installing."

    local macos_major
    macos_major=$(sw_vers -productVersion 2>/dev/null | cut -d. -f1)
    if [[ -n "$macos_major" ]] && (( macos_major < 15 )); then
        log "ERROR: SwiftDialog 3.x requires macOS 15 or later, this Mac has $(sw_vers -productVersion)."
        return 1
    fi

    local work pkg api_url u sig out rc
    work=$(mktemp -d /private/tmp/avi-sd.XXXXXX) || { log "ERROR: could not create a temporary folder."; return 1; }
    pkg="$work/dialog.pkg"

    api_url=$(curl -fsSL --connect-timeout 15 --max-time 60 \
        "https://api.github.com/repos/swiftDialog/swiftDialog/releases/latest" 2>>"$LOG" \
        | grep -o 'https://[^"]*\.pkg' | head -1)
    [[ -n "$api_url" ]] || log "Could not read the latest version from GitHub, using the fallback URL."

    for u in "$api_url" "$SWIFTDIALOG_FALLBACK_URL"; do
        [[ -n "$u" ]] || continue
        log "Downloading $u"
        if curl -fSL --retry 3 --connect-timeout 15 --max-time 300 -o "$pkg" "$u" 2>>"$LOG" && [[ -s "$pkg" ]]; then
            break
        fi
        log "Download failed."
        rm -f "$pkg"
    done
    if [[ ! -s "$pkg" ]]; then
        log "ERROR: could not download SwiftDialog (no internet access to GitHub?)."
        rm -rf "$work"; return 1
    fi

    # Verify that the package is signed by the publisher (Apple Developer ID)
    sig=$(pkgutil --check-signature "$pkg" 2>&1)
    log "Package signature: $(echo "$sig" | grep -E 'Status|Developer ID Installer' | sed 's/^ *//' | tr '\n' ' ')"
    if ! echo "$sig" | grep -qi "signed by a developer certificate issued by Apple"; then
        log "ERROR: the package has no valid Apple Developer ID signature. Not installing."
        rm -rf "$work"; return 1
    fi
    if ! echo "$sig" | grep -q "Developer ID Installer: .*${SWIFTDIALOG_SIGNER}"; then
        log "ERROR: the package is not signed by '${SWIFTDIALOG_SIGNER}'. Not installing."
        rm -rf "$work"; return 1
    fi
    if [[ -n "$SWIFTDIALOG_TEAM_ID" ]] && ! echo "$sig" | grep -q "(${SWIFTDIALOG_TEAM_ID})"; then
        log "ERROR: the package Team ID does not match ${SWIFTDIALOG_TEAM_ID}. Not installing."
        rm -rf "$work"; return 1
    fi

    out=$(installer -pkg "$pkg" -target / 2>&1); rc=$?
    log "installer returned $rc: $(echo "$out" | tail -2 | tr '\n' ' ')"
    rm -rf "$work"

    if swiftdialog_ok; then
        log "SwiftDialog $(sd_version) is installed."
        return 0
    fi
    log "ERROR: SwiftDialog is still not available (found: '$(sd_version)')."
    return 1
}

if install_swiftdialog; then SD_OK=1; else SD_OK=0; fi

if [[ $SUDO_OK -eq 1 && $SD_OK -eq 1 ]]; then
    echo "$VERSION" > "$VERSION_FILE"
    log "=== Installation finished ==="
    chmod 644 "$BASE"/logs/*.log 2>/dev/null; "$BASE/MakeLogCopy.sh" >/dev/null 2>&1
    exit 0
fi

# Do not save the version, so the script tries again on the next run
rm -f "$VERSION_FILE"
log "=== Installation completed with errors ==="
chmod 644 "$BASE"/logs/*.log 2>/dev/null; "$BASE/MakeLogCopy.sh" >/dev/null 2>&1
exit 1

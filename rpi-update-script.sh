#!/bin/bash

################################################################################
# Raspberry Pi OS Update and Setup Script
# Purpose: Updates system, firmware, and installs required packages
# Target: Raspberry Pi OS (Debian Trixie) on Raspberry Pi 4
################################################################################

#### Instructions for use ######################################################
# Make executable: chmod +x rpi-update-script.sh
# Local usage:  ./rpi-update-script.sh   (or sudo ./rpi-update-script.sh)
# Remote usage: ./rpi-update-script.sh --background
#   Prompts for the sudo password in the foreground, then detaches and logs to ~/<timestamp>-rpi-update.log
#   (Don't use "sudo nohup ... &": a backgrounded sudo can't read the password.)

set -e  # Exit on any error

# Configuration
SCRIPT_PATH="$(readlink -f "$0")"
SCRIPT_NAME="$(basename "$SCRIPT_PATH")"
FIRMWARE_CHECK_FILE="/tmp/rpi_firmware_updated.flag"
CRON_IDENTIFIER="rpi-update-autorestart"
REBOOT_NEEDED=0

# Set log file (reuse if this is a post-reboot run)
if [[ -f "$FIRMWARE_CHECK_FILE" ]]; then
    # On reboot, find the most recent log file from this session
    LATEST_LOG=$(ls -t /var/log/*-rpi-update.log 2>/dev/null | head -1)
    if [[ -n "$LATEST_LOG" ]]; then
        LOG_FILE="$LATEST_LOG"
    else
        LOG_FILE="/var/log/$(date +%Y%m%d_%H%M%S)-rpi-update.log"
    fi
else
    LOG_FILE="/var/log/$(date +%Y%m%d_%H%M%S)-rpi-update.log"
fi

################################################################################
# Logging function - outputs to both console and log file
################################################################################
log() {
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[${timestamp}] $*" | tee -a "$LOG_FILE"
}

log_section() {
    log ""
    log "================================================================================"
    log "$*"
    log "================================================================================"
}

find_existing_instances() {
    local current_start

    current_start="$(ps -o lstart= -p "$$" 2>/dev/null)"

    ps -eo pid=,ppid=,lstart=,args= | while read -r pid ppid day month date time year args; do
        local start_time

        start_time="$day $month $date $time $year"

        if [[ "$pid" == "$$" ]] || [[ "$pid" == "$PPID" ]] || [[ "$ppid" == "$$" ]]; then
            continue
        fi

        if [[ "$args" == *"$SCRIPT_PATH"* ]] || [[ "$args" == *"/$SCRIPT_NAME"* ]] || [[ "$args" == *"./$SCRIPT_NAME"* ]]; then
            if [[ -n "$current_start" ]] && [[ "$start_time" == "$current_start" ]]; then
                continue
            fi
            printf '%s\n' "$pid"
        fi
    done | sort -u
}

kill_existing_instances() {
    local existing_pids

    existing_pids="$(find_existing_instances)"
    if [[ -z "$existing_pids" ]]; then
        return 0
    fi

    log_section "Existing Script Instances Detected"
    log "Stopping previous instances of $SCRIPT_NAME"

    while read -r pid; do
        [[ -z "$pid" ]] && continue
        log "Sending SIGTERM to PID $pid"
        kill "$pid" 2>/dev/null || true
    done <<< "$existing_pids"

    sleep 2

    while read -r pid; do
        [[ -z "$pid" ]] && continue
        if kill -0 "$pid" 2>/dev/null; then
            log "PID $pid is still running; sending SIGKILL"
            kill -9 "$pid" 2>/dev/null || true
        fi
    done <<< "$existing_pids"
}

################################################################################
# Check if running with sudo
################################################################################
if [[ $EUID -ne 0 ]]; then
    # Prompt for the password in the foreground (works over SSH with a TTY),
    # then re-run as root, optionally detached so it survives disconnects.
    if ! sudo -v; then
        echo "sudo authentication failed"
        exit 1
    fi
    if [[ "$1" == "--background" ]]; then
        CONSOLE_LOG="$HOME/$(date +%Y%m%d_%H%M%S)-rpi-update.log"
        nohup sudo -n "$SCRIPT_PATH" > "$CONSOLE_LOG" 2>&1 < /dev/null &
        echo "Started in background (PID $!). Follow progress: tail -f $CONSOLE_LOG"
        exit 0
    fi
    exec sudo "$SCRIPT_PATH" "$@"
fi

kill_existing_instances

log_section "Raspberry Pi OS Update Script Started"
log "Log file: $LOG_FILE"
log "Hostname: $(hostname)"
log "Current OS: $(lsb_release -ds)"

################################################################################
# Stage 1: Package update and upgrade (only if not already done)
################################################################################
if [[ ! -f "$FIRMWARE_CHECK_FILE" ]]; then
    log_section "Stage 1: System Update and Upgrade"
    
    log "Updating package list..."
    apt update 2>&1 | tee -a "$LOG_FILE"
    
    log "Performing full system upgrade..."
    apt full-upgrade -y 2>&1 | tee -a "$LOG_FILE"
    
    log_section "Stage 2: Firmware Update"
    
    log "Checking and updating firmware..."
    # rpi-update has no -y flag and can ask several y/N prompts (initramfs, kernel bump),
    # so feed it endless 'y' answers; SKIP_WARNING=1 skips the kernel-bump warning.
    # The harmless "HTTP 422 ... commits/0" message on first run can be ignored.
    # Capture output to check if a reboot is needed
    if yes | SKIP_WARNING=1 rpi-update 2>&1 | tee -a "$LOG_FILE" | grep -i "Please reboot to apply the update\|A reboot is needed" > /dev/null; then
        REBOOT_NEEDED=1
        log "Firmware updated - reboot required"
        touch "$FIRMWARE_CHECK_FILE"
    else
        log "Firmware is up to date"
        rm -f "$FIRMWARE_CHECK_FILE"
    fi
    
else
    # This is after a reboot - verify firmware was updated
    log_section "Post-Reboot Verification"
    log "Verifying firmware version..."
    vcgencmd version 2>&1 | tee -a "$LOG_FILE"
    log "Firmware verification complete"
    rm -f "$FIRMWARE_CHECK_FILE"
fi

################################################################################
# Setup auto-restart and conditional reboot
################################################################################
if [[ $REBOOT_NEEDED -eq 1 ]]; then
    log_section "System Reboot Required - Setting Up Auto-Restart"
    
    # Remove any existing cron job for this script
    crontab -l 2>/dev/null | grep -v "$CRON_IDENTIFIER" | crontab - 2>/dev/null || true
    
    # Add @reboot cron job to automatically restart this script after reboot
    (crontab -l 2>/dev/null; echo "@reboot $SCRIPT_PATH # $CRON_IDENTIFIER") | crontab -
    log "Auto-restart cron job installed"
    
    log "Firmware was updated. System will reboot in 10 seconds..."
    log "This script will automatically restart after the reboot to complete setup."
    sleep 10
    log "Rebooting now..."
    reboot
    exit 0
fi

################################################################################
# Stage 3: Install required packages (only after firmware update verified)
################################################################################
if [[ ! -f "$FIRMWARE_CHECK_FILE" ]]; then
    log_section "Stage 3: Installing Required Packages"
    
    log "Installing pipx, jq, and tmux..."
    apt install -y pipx jq tmux 2>&1 | tee -a "$LOG_FILE"
    
    log "Verifying installed packages..."
    log "pipx version:"
    pipx --version 2>&1 | tee -a "$LOG_FILE"
    
    log "jq version:"
    jq --version 2>&1 | tee -a "$LOG_FILE"
    
    log "tmux version:"
    tmux -V 2>&1 | tee -a "$LOG_FILE"
    
    log_section "Script Completed Successfully"
    log "All updates and installations have completed."
    log "Full log available at: $LOG_FILE"
    
    # Clean up the auto-restart cron job
    log "Cleaning up auto-restart cron job..."
    crontab -l 2>/dev/null | grep -v "$CRON_IDENTIFIER" | crontab - 2>/dev/null || true
    rm -f "$FIRMWARE_CHECK_FILE"
    log "Cleanup complete."
    log "*** SCRIPT COMPLETE ***"
fi

exit 0

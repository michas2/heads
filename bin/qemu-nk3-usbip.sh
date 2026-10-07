#! /usr/bin/env bash
# Emulated Nitrokey 3 for the QEMU boards, using the USB/IP runner of the
# Nitrokey 3 firmware (docs/usbip.md in Nitrokey/nitrokey-3-firmware).
#
# The runner is built with its CCID interface, which Heads needs for both the
# OpenPGP card (gpg) and HOTP (hotp-verification), and with a fixed
# usbip-device: upstream usbip-device can answer a URB with more data than
# the host asked for, which crashes the host kernel's vhci-hcd with
# "kernel BUG at mm/usercopy.c" (nitrokey-3-firmware#261), and shifts control
# replies by one.  The fixed one is daringer/usbip-device bd-stor plus
# patches/usbip-device-<rev>.patch.
#
# The token is attached to the host with usbip and appears as a Nitrokey 3
# (20a0:42b2), which QEMU takes over with USB_TOKEN=Nitrokey3NFC.  Run this on
# the host, not in the Docker container, and start it before the container.

set -e

HEADS_DIR=$(cd "$(dirname "$0")/.." && pwd)

# Nitrokey 3 firmware main as of 2026-09-30
NK3_FW_REV=${NK3_FW_REV:-002156385c1d4da32192a6690ce12c07ea2f2e47}
NK3_FW_URL=${NK3_FW_URL:-https://github.com/Nitrokey/nitrokey-3-firmware.git}
# usbip-device with the fixes from daringer/usbip-device bd-stor: IN replies
# capped at the URB length, multi-packet bulk IN, control status ZLP dropped
USBIP_DEVICE_URL=https://github.com/daringer/usbip-device
USBIP_DEVICE_REV=2daeb4282dcafa6c2b82e83949d8566dacc16e19
USBIP_DEVICE_PATCH=$HEADS_DIR/patches/usbip-device-$USBIP_DEVICE_REV.patch

NK3_DIR=${NK3_DIR:-$HEADS_DIR/build/nk3-usbip}
NK3_SRC=$NK3_DIR/nitrokey-3-firmware
USBIP_DEVICE_SRC=$NK3_DIR/usbip-device
NK3_RUNNER=$NK3_DIR/target/release/usbip-runner

NK3_VID=20a0
NK3_PID=42b2
USBIP_PORT=3240
USBIP_BUSID=1-1

function usage() {
	cat <<USAGE_END
usage:
	$0 build
	$0 start [BOARD]
	$0 stop [BOARD]
	$0 status [BOARD]

commands:
	build: Fetch the Nitrokey 3 firmware ($NK3_FW_REV) into
		$NK3_DIR and build its USB/IP runner.
		Needs git, cargo (Rust >= the firmware's rust-toolchain.toml) and
		clang (bindgen).
	start: Start the runner and attach it to this host with usbip (sudo).
		Stops pcscd first, so it does not claim the token.  The token's
		storage and serial number persist in
		build/x86/BOARD/nk3-usbip/ (BOARD defaults to \$BOARD or
		qemu-coreboot-fbwhiptail-tpm2).
	stop: Detach the token and stop the runner.
	status: Show whether the runner runs and the token is attached.

Then run QEMU with the token, e.g.:
	./docker_repro.sh make BOARD=<board> USB_TOKEN=Nitrokey3NFC run
USAGE_END
}

function log() {
	echo "$@" >&2
}

function die() {
	log "$@"
	exit 1
}

function need() {
	local tool
	for tool in "$@"; do
		command -v "$tool" >/dev/null || die "$tool is required, please install it"
	done
}

function state_dir() {
	echo "$HEADS_DIR/build/x86/${1:-${BOARD:-qemu-coreboot-fbwhiptail-tpm2}}/nk3-usbip"
}

# sysfs path of the attached token, if any
function token_sysfs() {
	local dev
	for dev in /sys/bus/usb/devices/*; do
		[ "$(cat "$dev/idVendor" 2>/dev/null)" = "$NK3_VID" ] || continue
		[ "$(cat "$dev/idProduct" 2>/dev/null)" = "$NK3_PID" ] || continue
		# only devices on a vhci-hcd bus, not a real Nitrokey 3
		case "$(readlink -f "$dev")" in
		*/vhci_hcd*) echo "$dev" && return 0 ;;
		esac
	done
	return 1
}

function runner_pid() {
	local pid
	pid=$(cat "$1/runner.pid" 2>/dev/null) || return 1
	kill -0 "$pid" 2>/dev/null || return 1
	echo "$pid"
}

function listening() {
	ss -Hltn "sport = :$USBIP_PORT" 2>/dev/null | grep -q .
}

function cmd_build() {
	need git cargo
	mkdir -p "$NK3_DIR"
	if [ ! -d "$NK3_SRC/.git" ]; then
		git clone "$NK3_FW_URL" "$NK3_SRC"
	fi
	git -C "$NK3_SRC" fetch -q origin "$NK3_FW_REV" 2>/dev/null || true
	git -C "$NK3_SRC" checkout -q --force "$NK3_FW_REV"

	# Use the fixed usbip-device (see the top of this file)
	if [ ! -d "$USBIP_DEVICE_SRC/.git" ]; then
		git clone "$USBIP_DEVICE_URL" "$USBIP_DEVICE_SRC"
	fi
	git -C "$USBIP_DEVICE_SRC" fetch -q origin "$USBIP_DEVICE_REV" 2>/dev/null || true
	git -C "$USBIP_DEVICE_SRC" checkout -q --force "$USBIP_DEVICE_REV"
	git -C "$USBIP_DEVICE_SRC" apply "$USBIP_DEVICE_PATCH"
	sed -i "/^\[patch.crates-io\]/a usbip-device = { path = \"$USBIP_DEVICE_SRC\" }" \
		"$NK3_SRC/Cargo.toml"

	# bindgen (littlefs2-sys) needs clang's headers; fall back to gcc's
	if ! command -v clang >/dev/null && command -v gcc >/dev/null; then
		export BINDGEN_EXTRA_CLANG_ARGS="${BINDGEN_EXTRA_CLANG_ARGS:--I$(gcc -print-file-name=include)}"
	fi

	(cd "$NK3_SRC/runners/usbip" &&
		CARGO_TARGET_DIR="$NK3_DIR/target" cargo build --release --features ccid)
	log "Built $NK3_RUNNER"
}

function cmd_start() {
	local state pid i
	need usbip ss sudo
	[ -x "$NK3_RUNNER" ] || die "$NK3_RUNNER not found, run '$0 build' first"
	state=$(state_dir "$1")
	mkdir -p "$state"

	if token_sysfs >/dev/null; then
		log "Emulated Nitrokey 3 already attached"
		return 0
	fi

	# pcscd would claim the CCID interface and keep it from QEMU
	if systemctl is-active -q pcscd.socket 2>/dev/null || systemctl is-active -q pcscd.service 2>/dev/null; then
		log "Stopping pcscd so it does not claim the token (restart later: sudo systemctl start pcscd.socket)"
		sudo systemctl stop pcscd.socket pcscd.service
	fi

	if ! pid=$(runner_pid "$state"); then
		listening && die "Port $USBIP_PORT is already in use, is another USB/IP runner running?"
		# Fixed serial so the token keeps its identity across runs
		[ -s "$state/serial" ] ||
			echo "0x$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')" >"$state/serial"
		nohup "$NK3_RUNNER" \
			--ifs "$state/ifs.bin" \
			--efs "$state/efs.bin" \
			--serial "$(cat "$state/serial")" \
			>"$state/runner.log" 2>&1 &
		echo $! >"$state/runner.pid"
		# Do not probe the port with a connection: the runner panics on
		# connection errors.  Wait for the listening socket instead.
		for i in $(seq 50); do
			listening && break
			kill -0 "$(cat "$state/runner.pid")" 2>/dev/null ||
				die "Runner exited, see $state/runner.log"
			sleep 0.1
		done
		listening || die "Runner does not listen on port $USBIP_PORT, see $state/runner.log"
		log "Runner started (log: $state/runner.log)"
	fi

	sudo modprobe vhci-hcd
	sudo usbip attach -r 127.0.0.1 -b "$USBIP_BUSID"
	for i in $(seq 50); do
		token_sysfs >/dev/null && break
		sleep 0.1
	done
	token_sysfs >/dev/null || die "Token did not show up after usbip attach, see $state/runner.log"
	log "Emulated Nitrokey 3 ($NK3_VID:$NK3_PID) attached at $(token_sysfs)"
	log "Run QEMU with USB_TOKEN=Nitrokey3NFC"
}

function cmd_stop() {
	local state pid port
	state=$(state_dir "$1")
	# usbip port lists "Port NN: <Port in Use> ... 20a0:42b2 ..."
	if command -v usbip >/dev/null; then
		port=$(sudo usbip port 2>/dev/null | awk -v id="$NK3_VID:$NK3_PID" '
			/^Port [0-9]+:/ { sub(":", "", $2); p = $2 }
			index($0, id) { print p; exit }')
		[ -n "$port" ] && sudo usbip detach -p "$port"
	fi
	if pid=$(runner_pid "$state"); then
		kill "$pid"
		log "Runner stopped"
	fi
	rm -f "$state/runner.pid"
}

function cmd_status() {
	local state pid
	state=$(state_dir "$1")
	if pid=$(runner_pid "$state"); then
		log "Runner: running (pid $pid, log: $state/runner.log)"
	else
		log "Runner: not running"
	fi
	if token_sysfs >/dev/null; then
		log "Token: attached at $(token_sysfs)"
	else
		log "Token: not attached"
	fi
}

case "$1" in
build) cmd_build ;;
start) cmd_start "$2" ;;
stop) cmd_stop "$2" ;;
status) cmd_status "$2" ;;
-h | --help | help) usage ;;
*) usage >&2 && exit 1 ;;
esac

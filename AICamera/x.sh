source "$(dirname -- "${BASH_SOURCE[0]}")/../lib/share.sh" || exit 1

xDir=~/"OSPath/AICamera"
dir_ftp="/mnt/reserved/10.1.13.207"

# Loop through all parameters passed to the script
echo "param 0: $0"
i=1
for arg in "$@"; do
    echo "param $i: $arg"
    ((i++))
done
echo ""

timestamp=$(TZ='UTC-8' date +"%H%M%S")
# echo "timestamp:"$timestamp

product=$(fw_printenv | grep '^product=' | cut -d '=' -f2)
# ai_camera_plus or vision_hub_plus 
echo "product:$product"

hostname_value=$(hostname)
hostname_prefix=$(echo "$hostname_value" | awk -F'-' '{print $1}')
# aicamera, aibox or visionhub
echo "hostname_prefix:$hostname_prefix"

primax_dir="/home/root/primax"
[ -d "$primax_dir" ] || primax_dir="/root/primax"
echo "primax_dir:$primax_dir"

project_string_file="$primax_dir/misc/project_string"
if [ -f "$project_string_file" ]; then
	project_string=$(tr -d '\r\n' < "$project_string_file")
fi
if [ "$hostname_prefix" = "ATOM" ]; then
	project_string="amr"
elif [ -z "$project_string" ]; then
	if [[ "$hostname_prefix" == "visionhub" || "$product" == "vision_hub_plus" ]]; then
		project_string="visionhub"
	else
		project_string="aicamera"
	fi
fi
echo "project_string:"$project_string

# Load device path from config
camera_uvc_conf="$primax_dir/misc/camera_uvc.conf"
if [ -f "$camera_uvc_conf" ]; then
  device_uvc=$(cat "$camera_uvc_conf")
fi
if [ -z "$device_uvc" ]; then
  device_uvc="/dev/video137"
fi
# echo "device_uvc:$device_uvc"

is_aicamera() {
	[[ "$hostname_prefix" == "aicamera" || "$hostname_prefix" == "aibox" || "$product" == "ai_camera_plus" ]]
}

is_visionhub() {
	[[ "$hostname_prefix" == "visionhub" || "$product" == "vision_hub_plus" ]]
}

find_cis_camera() {
	local devices camera
	devices=$(v4l2-ctl --list-devices) || return
	camera=$(awk '
		/^[^[:space:]]/ { camera_group = ($0 ~ /^mtk-v4l2-camera/) }
		camera_group && $1 ~ /^\/dev\/video[0-9]+$/ { print $1; exit }
	' <<< "$devices")
	if [ -z "$camera" ]; then
		printf '%s\n' 'No MediaTek CSI video device found.' >&2
		return 1
	fi
	printf '%s\n' "$camera"
}

install_iq_tree() (
	local source="$1" destination="$2" kind="$3"
	local parent="${destination%/*}" stage

	mkdir -p -- "$parent" || exit
	exec 8<"$parent" || exit
	flock -x 8 || exit
	stage=$(mktemp -d "$parent/.iq-update.XXXXXX") || exit
	trap 'if [ ! -e "$stage/previous" ] && [ ! -L "$stage/previous" ]; then rm -rf -- "$stage"; fi' EXIT

	if [ "$kind" = "archive" ]; then
		unzip -o "$source" -d "$stage" || exit
	else
		[ -d "$source" ] || { printf 'Missing IQ DB directory: %s\n' "$source" >&2; exit 1; }
		mkdir -- "$stage/db_tmp" || exit
		cp -a -- "$source/." "$stage/db_tmp/" || exit
	fi

	if [ ! -d "$stage/db_tmp" ] || [ -L "$stage/db_tmp" ] ||
		[ -z "$(find "$stage/db_tmp" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
		printf 'Empty or missing IQ DB directory from %s\n' "$source" >&2
		exit 1
	fi

	if [ -e "$destination" ] || [ -L "$destination" ]; then
		mv -T -- "$destination" "$stage/previous" || exit
	fi

	if ! mv -T -- "$stage/db_tmp" "$destination"; then
		if [ -e "$stage/previous" ] || [ -L "$stage/previous" ]; then
			mv -T -- "$stage/previous" "$destination" ||
				printf 'Previous IQ DB saved at %s\n' "$stage/previous" >&2
		fi
		exit 1
	fi
	rm -rf -- "$stage"
)

wait_for_runtime_process() {
	local state="$1" expected_status=0 deadline=$((SECONDS + 5)) status
	shift
	[ "$state" = "stop" ] && expected_status=1

	while :; do
		status=0
		pgrep "$@" >/dev/null || status=$?
		[ "$status" -eq "$expected_status" ] && return 0
		[ "$status" -gt 1 ] && return 1
		if [ "$SECONDS" -ge "$deadline" ]; then
			echo "Timed out waiting for ${@: -1} to $state." >&2
			return 1
		fi
		sleep 0.1
	done
}

# Use the robot's own discovery settings for CLI queries and camera reloads.
orbbec_ros_env() {
	local domain
	domain=$(fw_printenv -n ros_domain_id 2>/dev/null)
	if [[ "$domain" =~ ^[0-9]+$ ]]; then
		export ROS_DOMAIN_ID="$domain"
	fi
	if [ -r /etc/fastdds/super_client.xml ]; then
		export FASTRTPS_DEFAULT_PROFILES_FILE=/etc/fastdds/super_client.xml
		export ROS_DISCOVERY_SERVER=127.0.0.1:11811 ROS_LOCALHOST_ONLY=0
	fi
}

# The GUI opens the selected device itself. Keep a supervisor alive across SSH logout.
orbbec_utility() {
	local log=/tmp/orbbec-utility.log
	[ -x /usr/bin/orbbec-utility ] || { echo "Missing /usr/bin/orbbec-utility" >&2; return 1; }
	if pgrep -x orbbec-utility >/dev/null; then
		echo "Orbbec Utility is already running" >&2
		return 1
	fi
	export XDG_RUNTIME_DIR=/run/user/0 WAYLAND_DISPLAY=wayland-1
	nohup python3 -u - "$@" >>"$log" 2>&1 <<'PY' &
import fcntl
import json
from pathlib import Path
import subprocess
import sys
import time

def cameras():
    result = {}
    for path in Path('/proc').glob('[0-9]*/cmdline'):
        try:
            args = path.read_bytes().decode(errors='replace').split('\0')
            if not args[0].endswith('/component_container') or '__node:=camera_container' not in args:
                continue
            for arg in args:
                if arg.startswith('__ns:=/camera_'):
                    result[arg.split(':=')[1]] = path.parent.name
        except OSError:
            continue
    return result

def reload_camera():
    import rclpy
    from std_msgs.msg import String
    rclpy.init(args=[])
    node = rclpy.create_node('orbbec_utility_restore')
    replies = []

    def receive(msg):
        try:
            event = json.loads(msg.data)
        except ValueError:
            return
        if isinstance(event, dict) and event.get('event') == 'reload_camera_complete':
            replies.append(event)

    node.create_subscription(String, '/ui_event', receive, 10)
    publisher = node.create_publisher(String, '/ui_event', 10)
    try:
        deadline = time.monotonic() + 15
        while not any(i.node_name == 'nmgr_control' for i in node.get_subscriptions_info_by_topic('/ui_event')):
            if time.monotonic() >= deadline:
                raise RuntimeError('nmgr_control unavailable')
            rclpy.spin_once(node, timeout_sec=0.2)
        time.sleep(2)
        publisher.publish(String(data=json.dumps({'event': 'reload_camera'})))
        deadline = time.monotonic() + 45
        while not replies and time.monotonic() < deadline:
            rclpy.spin_once(node, timeout_sec=0.2)
        if not replies or not replies[0].get('ok'):
            raise RuntimeError('camera reload failed or timed out')
    finally:
        node.destroy_node()
        rclpy.shutdown()

if sys.argv[1:] == ['reload']:
    reload_camera()
    print('Camera manager confirmed relaunch')
    sys.exit(0)

lock = open('/run/orbbec-utility.lock', 'a')
fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
before = cameras()
managed = subprocess.run(['pgrep', '-f', '(^|/)ros2 launch wheeltec_nav2 camera_switch_launch[.]py( |$)'],
                         stdout=subprocess.DEVNULL).returncode == 0
print(time.ctime(), 'Camera containers before Utility:', before)
status = subprocess.call(['/usr/bin/orbbec-utility', *sys.argv[1:]], stdin=subprocess.DEVNULL)
print('Utility exited:', status)
missing = before.keys() - cameras().keys()
if missing:
    if not managed:
        sys.exit('Manual camera launch stopped. Relaunch the original command for ' + str(missing))
    print('Requesting camera reload for', missing)
    reload_camera()
    for _ in range(60):
        if before.keys() <= cameras().keys():
            print('Camera containers restored:', cameras())
            break
        time.sleep(1)
    else:
        sys.exit('Missing camera containers: ' + str(before.keys() - cameras().keys()))
sys.exit(status)
PY
	echo "Orbbec supervisor PID $! — log: $log"
}

# Stop running Orbbec camera launches (node_manager's camera_switch_launch.py and
# manual "ros2 launch orbbec_camera ..." runs) and everything they started, so a
# new launch can open the USB devices. node_manager does not respawn the camera.
stop_orbbec_cameras() {
	# Match only the launch commands themselves (not editors/greps mentioning the file).
	local pattern='ros2 launch (wheeltec_nav2 camera_switch_launch\.py|orbbec_camera [a-z0-9_]+\.launch\.py)'
	local -a roots=() tree=() queue=()
	local pid child sig deadline alive

	while read -r pid; do
		[ -n "$pid" ] && [ "$pid" != "$$" ] && [ "$pid" != "$BASHPID" ] && roots+=("$pid")
	done < <(pgrep -f "$pattern")
	if [ "${#roots[@]}" -eq 0 ]; then
		echo "No running Orbbec camera launch found"
		return 0
	fi

	queue=("${roots[@]}")
	while [ "${#queue[@]}" -gt 0 ]; do
		pid="${queue[0]}"
		queue=("${queue[@]:1}")
		tree+=("$pid")
		while read -r child; do
			[ -n "$child" ] && queue+=("$child")
		done < <(pgrep -P "$pid")
	done

	log_separator "Stopping Orbbec camera processes"
	for pid in "${tree[@]}"; do
		[ -r "/proc/$pid/cmdline" ] && printf '%s\t%s\n' "$pid" "$(tr '\0' ' ' < "/proc/$pid/cmdline")"
	done

	# SIGINT lets ros2 launch shut its nodes down cleanly; escalate if anything lingers.
	for sig in INT TERM KILL; do
		if [ "$sig" = "INT" ]; then
			kill -INT "${roots[@]}" 2>/dev/null
		else
			echo "Camera processes still running, sending SIG$sig"
			kill -"$sig" "${tree[@]}" 2>/dev/null
		fi
		deadline=$((SECONDS + 5))
		while :; do
			alive=no
			for pid in "${tree[@]}"; do
				kill -0 "$pid" 2>/dev/null && { alive=yes; break; }
			done
			[ "$alive" = no ] && { echo "Orbbec camera processes stopped"; return 0; }
			[ "$SECONDS" -ge "$deadline" ] && break
			sleep 0.2
		done
	done
	echo "Failed to stop Orbbec camera processes" >&2
	return 1
}

restart_firmware() (
	local mode="$1"
	flock -x 9 || exit 1

	if pgrep -x fw_watchdog.sh >/dev/null; then
		# Start a fresh watchdog so it cannot act on a check made before the restart.
		trap '
			if pgrep -x fw_watchdog.sh >/dev/null; then
				:
			elif [ "$?" -eq 1 ]; then
				fw_watchdog.sh 9>&- &
				wait_for_runtime_process start -x fw_watchdog.sh || exit 1
			fi
		' EXIT
		trap 'exit 129' HUP
		trap 'exit 130' INT
		trap 'exit 143' TERM
		pkill -x fw_watchdog.sh
	elif [ "$?" -ne 1 ]; then
		exit 1
	fi
	wait_for_runtime_process stop -x fw_watchdog.sh || exit 1

	pkill -x fw_daemon
	if [ "$mode" = "all" ]; then
		pkill vision_box
		pkill -x mediamtx
		wait_for_runtime_process stop vision_box || exit 1
		wait_for_runtime_process stop -x mediamtx || exit 1
	fi
	wait_for_runtime_process stop -x fw_daemon || exit 1

	if [ "$mode" = "all" ]; then
		vision_box_DualCam 9>&- &
	fi
	fw_daemon 9>&- &
	if [ "$mode" = "all" ]; then
		mediamtx /etc/mediamtx/mediamtx.yml 9>&- &
		wait_for_runtime_process start vision_box || exit 1
		wait_for_runtime_process start -x mediamtx || exit 1
	fi
	wait_for_runtime_process start -x fw_daemon
) 9>/run/ospath-firmware-restart.lock

check_usb_bus() {
	local device port busnum devnum vendor product_id manufacturer product_name speed
	local found=0

	if [ ! -d /sys/bus/usb/devices ]; then
		echo "USB device information is unavailable: /sys/bus/usb/devices not found." >&2
		return 1
	fi

	log_separator "USB devices and negotiated link speeds"
	printf '%-12s %-5s %-5s %-10s %-14s %s\n' "PORT" "BUS" "DEV" "VID:PID" "SPEED (Mb/s)" "DEVICE"
	for device in /sys/bus/usb/devices/*; do
		# Device entries have idVendor; skip USB interface entries (e.g. 1-1:1.0).
		[ -r "$device/idVendor" ] || continue
		found=1
		port=${device##*/}
		busnum=$(cat "$device/busnum" 2>/dev/null)
		devnum=$(cat "$device/devnum" 2>/dev/null)
		vendor=$(cat "$device/idVendor" 2>/dev/null)
		product_id=$(cat "$device/idProduct" 2>/dev/null)
		manufacturer=$(cat "$device/manufacturer" 2>/dev/null)
		product_name=$(cat "$device/product" 2>/dev/null)
		speed=$(cat "$device/speed" 2>/dev/null)
		[ -n "$product_name" ] || product_name="Unknown device"
		case "$port" in
			usb*) product_name="$product_name [root hub]" ;;
		esac
		printf '%-12s %-5s %-5s %-10s %-14s %s\n' \
			"$port" "${busnum:--}" "${devnum:--}" "$vendor:${product_id:----}" \
			"${speed:-unknown}" "${manufacturer:+$manufacturer }$product_name"
	done
	[ "$found" -eq 1 ] || echo "No USB devices found."
	echo "Speeds are negotiated link rates, not measured transfer throughput."
	echo "Common rates (Mb/s): 1.5 = low, 12 = full, 480 = high, 5000/10000/20000 = SuperSpeed variants."

	if command -v lsusb >/dev/null 2>&1; then
		log_separator "lsusb"
		lsusb
		log_separator "USB topology (lsusb -t)"
		lsusb -t || echo "USB topology unavailable (lsusb -t is not supported or failed)." >&2
	else
		echo "lsusb is not installed; device names and speeds above come from sysfs."
	fi

	log_separator "USB host controller paths"
	for device in /sys/bus/usb/devices/usb*; do
		[ -d "$device" ] || continue
		readlink -f "$device"
	done
}

setup_wayland_env() {
	local runtime_dir_candidate
	local wayland_candidate
	local socket_path

	if [ -n "$XDG_RUNTIME_DIR" ] && [ -n "$WAYLAND_DISPLAY" ] && [ -S "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ]; then
		return 0
	fi

	for socket_path in \
		"/run/user/$(id -u)/wayland-0" \
		"/run/user/$(id -u)/wayland-1" \
		"/run/wayland-0" \
		"/run/wayland-1"; do
		if [ -S "$socket_path" ]; then
			runtime_dir_candidate=$(dirname "$socket_path")
			wayland_candidate=$(basename "$socket_path")
			export XDG_RUNTIME_DIR="$runtime_dir_candidate"
			export WAYLAND_DISPLAY="$wayland_candidate"
			return 0
		fi
	done

	echo "Warning: No Wayland socket found; continuing without Wayland environment." >&2
	return 1
}

upload_path_with_rsync() {
	local src_path="$1"
	local remote_user="$2"
	local remote_host="$3"
	local remote_dir="$4"
	local rsync_src_path

	if [ -z "$src_path" ] || [ -z "$remote_user" ] || [ -z "$remote_host" ] || [ -z "$remote_dir" ]; then
		echo "upload_path_with_rsync: missing argument"
		return 1
	fi

	local abs_path
	abs_path="$(readlink -f "$src_path")"
	if [ ! -e "$abs_path" ]; then
		echo "Error: File or directory not found: $abs_path"
		return 1
	fi

	rsync_src_path="$abs_path"
	if [ -d "$abs_path" ] && [[ "$src_path" == */ ]]; then
		rsync_src_path="$abs_path/"
	fi

echo "Uploading $abs_path -> $remote_user@$remote_host:$remote_dir/"
rsync -avz -e ssh "$rsync_src_path" "$remote_user@$remote_host:$remote_dir/"
}

run_device_ftp_command() {
	local action arg1 arg2 arg3 option project_override=""
	local -a ftp_args=()
	while [ "$#" -gt 0 ]; do
		case "$1" in
			-p=*|--project=*)
				project_override="${1#*=}"
				;;
			-p|--project)
				option="$1"
				shift
				if [ "$#" -eq 0 ]; then
					echo "Missing project name for $option" >&2
					return 1
				fi
				project_override="$1"
				;;
			*)
				ftp_args+=("$1")
				shift
				continue
				;;
		esac
		if [[ ! "$project_override" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]; then
			echo "Invalid project name: $project_override (use letters, digits, _ or -)" >&2
			return 1
		fi
		shift
	done
	action="${ftp_args[0]}"
	arg1="${ftp_args[1]}"
	arg2="${ftp_args[2]}"
	arg3="${ftp_args[3]}"
	case "$action" in
		""|all|sync|up) ;;
		*)
			echo "Unknown FTP action: $action" >&2
			echo "Usage: $0 aic ftp [-p=<project>] [all|sync {up|down} [all]|up <file-or-dir>|up mac <file-or-dir> [remote_dir]]" >&2
			return 1
			;;
	esac
	local ftp_user="gray.lin"
	local ftp_pass="Zx03310331"
	local ftp_host="10.1.13.207"
	local dir_prj="${project_override:-$project_string}"
	local dir_ssh_remote
	local dir_ftp_remote
	local dir_local="/mnt/reserved"
	local dir_local_cache="$dir_local/$ftp_host"
	local dir_exec="$primax_dir"

	if [ -z "$dir_prj" ]; then
		dir_prj="aicamera"
		if is_visionhub ; then
			dir_prj="visionhub"
		fi
	fi

	dir_ssh_remote="/FTP/Public/gray/$dir_prj"
	dir_ftp_remote="Public/gray/$dir_prj"

	stop_runtime_processes() {
		pkill fw_watchdog.sh
		pkill vision_box
		pkill fw_daemon
	}

	sync_runtime_files() {
		if [ ! -d "$dir_local_cache" ]; then
			echo "Local cache not found: $dir_local_cache"
			return 1
		fi

		if [ -f "$dir_local_cache/vision_box_DualCam" ]; then
			cp -f "$dir_local_cache/vision_box_DualCam" "$dir_exec/" || return 1
			chmod 755 "$dir_exec/vision_box_DualCam" || return
		fi

		if [ -f "$dir_local_cache/fw_daemon" ]; then
			cp -f "$dir_local_cache/fw_daemon" "$dir_exec/" || return 1
			chmod 755 "$dir_exec/fw_daemon" || return
		fi

		if [ -f "$dir_local_cache/fw_ota.sh" ]; then
			chmod 755 "$dir_local_cache/fw_ota.sh"
		fi
	}

	mkdir -p "$dir_local_cache" || return 1

	if [ "$action" = "sync" ]; then
		echo "use rsync..."

		case "$arg1" in
			up)
				run_cmd rsync -avz -e ssh \
					"$dir_local_cache/" \
					"$ftp_user@$ftp_host:$dir_ssh_remote/"
				;;
			down)
				if [ "$arg2" = "all" ]; then
					rsync -avz -e ssh \
						"$ftp_user@$ftp_host:$dir_ssh_remote/" \
						"$dir_local_cache/" || return
				else
					rsync -avz -e ssh \
						--exclude 'IQ_DB/' \
						--exclude 'hikrobot/' \
						"$ftp_user@$ftp_host:$dir_ssh_remote/" \
						"$dir_local_cache/" || return
				fi

				stop_runtime_processes
				sync_runtime_files || return 1
				;;
			*)
				echo "Usage: $0 aic ftp sync {up|down} [all]"
				return 1
				;;
		esac

	elif [ "$action" = "up" ]; then
		echo "upload path..."

		if [ "$arg1" = "mac" ]; then
			local host_PC="MAC206554.local"
			local user_PC="test"
			local dir_PC_default="/Users/test/Downloads"
			local path_to_upload="$arg2"
			local dir_PC="${arg3:-$dir_PC_default}"

			if [ -z "$path_to_upload" ]; then
				echo "Usage: $0 aic ftp up mac <file-or-dir> [remote_dir]"
				return 1
			fi

			upload_path_with_rsync "$path_to_upload" "$user_PC" "$host_PC" "$dir_PC" || return 1
		else
			local path_to_upload="$arg1"

			if [ -z "$path_to_upload" ]; then
				echo "Usage: $0 aic ftp up <file-or-dir>"
				echo "Usage: $0 aic ftp up mac <file-or-dir> [remote_dir]"
				return 1
			fi

			upload_path_with_rsync "$path_to_upload" "$ftp_user" "$ftp_host" "$dir_ssh_remote" || return 1
		fi

	else
		echo "use wget..."
		mkdir -p "$dir_local" || return 1
		cd "$dir_local" || return 1

		if [ "$action" = "all" ]; then
			echo "wget --mirror ftp://$ftp_host/$dir_ftp_remote/"
			wget --mirror \
				--cut-dirs=3 \
				--no-parent \
				--user="$ftp_user" \
				--password="$ftp_pass" \
				"ftp://$ftp_host/$dir_ftp_remote/" || return
		else
			echo "wget --mirror ftp://$ftp_host/$dir_ftp_remote/ (exclude IQ_DB hikrobot)"
			wget --mirror \
				--cut-dirs=3 \
				--no-parent \
				--user="$ftp_user" \
				--password="$ftp_pass" \
				--exclude-directories="$dir_ftp_remote/IQ_DB,$dir_ftp_remote/hikrobot" \
				"ftp://$ftp_host/$dir_ftp_remote/" || return
		fi

		if is_aicamera || is_visionhub; then
			echo "Updating firmware files..."
			stop_runtime_processes
			sync_runtime_files || return 1
			echo "Update done"
		else
			echo "Skip..."
		fi
	fi
}

case "$1" in
fixt)
	find . -exec touch {} +
	;;

ccm)
		echo "ccm..."
		dir_ccm="$primax_dir/10.1.13.207/ccm_db"
		dir_iq_dev="/usr/share/mtkcam/DataSet/SQLiteModule/db"
		filePath="tuning_DB/imx214_mipi_raw"
		fileName1="ISP_param.db"
		fileName2="ISP_mapping.db"

		if [ -z "$2" ]; then
			printf 'Usage: %s ccm <source-directory>\n' "$0" >&2
			exit 1
		fi

		fileReplace1="$dir_ccm/$2/$fileName1"
		fileTarget1="$dir_iq_dev/$filePath/$fileName1"
		fileReplace2="$dir_ccm/$2/$fileName2"
		fileTarget2="$dir_iq_dev/$filePath/$fileName2"

		run_cmd cp -f $fileReplace1 $fileTarget1
		run_cmd cp -f $fileReplace2 $fileTarget2
		sync
		md5sum $fileReplace1
		md5sum $fileTarget1
		md5sum $fileReplace2
		md5sum $fileTarget2
	;;

# copy to
cp)

	if [ "$2" = "h" ]; then
		path="$HOME"
		cp -rf $3 $path 
	elif [ "$2" = "m" ]; then
		mark_file="$HOME/tmp/cp_m"

		if [ -n "$3" ]; then
			if ! marked_path=$(realpath "$3" 2>/dev/null); then
				marked_path=$(readlink -f "$3" 2>/dev/null)
			fi
			if [ -z "$marked_path" ]; then
				echo "Invalid file path: $3"
				exit 1
			fi
			mkdir -p "$HOME/tmp" || exit 1
			printf '%s\n' "$marked_path" > "$mark_file"
			echo "mark copy source: $marked_path"
		else
			if [ ! -f "$mark_file" ]; then
				echo "No marked file path: $mark_file"
				exit 1
			fi

			marked_path=$(cat "$mark_file")
			if [ -z "$marked_path" ]; then
				echo "Marked file path is empty: $mark_file"
				exit 1
			fi

			fname=$(basename "$marked_path")
			run_cmd cp -rf "$marked_path" "$PWD/$fname"
		fi
		exit $?
	elif [ "$2" = "ftp" ]; then
		path="$dir_ftp"
		mkdir -p "$path" || exit 1
		cp -rf $3 $path 
	fi
	echo "copy $3 to $path"

	;;

# move to current directory
mv)

	if [ "$2" = "m" ]; then
		mark_file="$HOME/tmp/mv_m"

		if [ -n "$3" ]; then
			if ! marked_path=$(realpath "$3" 2>/dev/null); then
				marked_path=$(readlink -f "$3" 2>/dev/null)
			fi
			if [ -z "$marked_path" ]; then
				echo "Invalid file path: $3"
				exit 1
			fi
			mkdir -p "$HOME/tmp" || exit 1
			printf '%s\n' "$marked_path" > "$mark_file"
			echo "mark move source: $marked_path"
		else
			if [ ! -f "$mark_file" ]; then
				echo "No marked file path: $mark_file"
				exit 1
			fi

			marked_path=$(cat "$mark_file")
			if [ -z "$marked_path" ]; then
				echo "Marked file path is empty: $mark_file"
				exit 1
			fi

			fname=$(basename "$marked_path")
			run_cmd mv "$marked_path" "$PWD/$fname"
		fi
		exit $?
	fi

	echo "Unknown target: $2"
	exit 1
	;;

ps)
	if [ "$2" != "" ]; then
		run_cmd --pipe ps aux -- grep $2
	fi
	;;

ot)
	i2cbus=7
	if [ "$2" = "ck" ]; then
		run_cmd i2cdetect -r -y "$i2cbus"
	elif [ "$2" = "r8" ]; then
		echo "read 8*8... i2ctransfer -y $i2cbus w2@0x68 0x4E 0x00 r141"
		i2ctransfer -y $i2cbus w2@0x68 0x4E 0x00 r141
	elif [ "$2" = "r16" ]; then
		echo "read 16*16... i2ctransfer -y $i2cbus w2@0x68 0x4E 0x00 r525"
		i2ctransfer -y $i2cbus w2@0x68 0x4E 0x00 r525
	fi
	;;

# AICamera 
aic)

	if [ "$2" = "log" ]; then
		if [ "$3" = "j" ]; then
			if [ "$4" = "f" ]; then
				journalctl -f --no-pager -o short-iso | stdbuf -oL tee log.txt
			else
				journalctl -f --no-pager -o short-iso
			fi	
		elif [ "$3" = "k" ]; then
			dmesg -wT
		elif [ "$3" = "c" ]; then
			journalctl --rotate
			journalctl --vacuum-time=1s

			dmesg -C

			for f in \
				/var/log/syslog \
				/var/log/messages \
				/var/log/kern.log
			do
				[ -f "$f" ] && truncate -s 0 "$f"
			done

			sync
		fi

	elif [ "$2" = "install" ]; then
		if [ "$3" = "codex" ]; then
			curl -fsSL https://chatgpt.com/codex/install.sh | sh
			export PATH="$HOME/.local/bin:$PATH"
			hash -r
			which codex
			codex --version
		fi

	elif [ "$2" = "ck" ]; then
		if [ "$3" = "dp" ]; then
			echo "display port..."
			run_cmd fw_printenv list_dtbo boot_conf
			run_cmd i2cdetect -r -y 0
			run_cmd i2cdetect -r -y 4
			run_cmd modeprint mediatek
			run_cmd ls /sys/class/drm/
			run_cmd cat /sys/class/drm/card0-DP-1/status

		elif [ "$3" = "sound" ]; then
			# runuser -u weston -- env XDG_RUNTIME_DIR=/run/user/1000 speaker-test -D pipewire -c 2 -t sine -f 1000 -l 1

			sudo -u weston env \
			XDG_RUNTIME_DIR=/run/user/1000 \
			PULSE_SERVER=unix:/run/user/1000/pulse/native \
			gst-launch-1.0 -v \
			audiotestsrc wave=sine freq=1000 volume=0.2 num-buffers=240 \
			! audioconvert \
			! audioresample \
			! pulsesink

		elif [ "$3" = "uboot" ]; then
			run_cmd fw_printenv list_dtbo boot_conf

		elif [ "$3" = "usb" ]; then
			check_usb_bus

		elif [ "$3" = "1715" ]; then
			echo "RT1715..."
			if [ "$4" = "int" ]; then
				echo "interrupt..."
				cat /proc/interrupts | grep -iE 'rt171|tcp|tcpc|gpio|55'
			elif [ "$4" = "k" ]; then
				run_cmd --pipe dmesg -w -- grep -iE 'rt1715|rt1711|tcpm|type.?c|usb|xhci|dp|altmode'
			elif [ "$4" = "udev" ]; then
				run_cmd --pipe udevadm monitor --kernel --udev -- grep -iE 'typec|usb|drm|display|connector'
			elif [ "$4" = "gpio" ]; then
				run_cmd gpiomon --chip gpiochip0 --num-events=0 55
			elif [ "$4" = "cc" ]; then
				run_cmd cat /sys/kernel/debug/usb/tcpm-7-004e/log
			else
				run_cmd i2cdetect -r -y 7
				run_cmd gpioget --chip gpiochip0 55

			fi

		elif [ "$3" = "pkg" ]; then
			echo "opkg list-installed..."
			if [ "$4" != "" ]; then
				opkg list-installed | grep --color=auto $4
			else
				opkg list-installed
			fi

		elif [ "$3" = "tof" ]; then
			echo "tof sensor..."
			run_cmd i2cdetect -r -y 1
		
		elif [ "$3" = "cam" ]; then
			echo "camera..."

			if [ "$4" = "usb" ] || [ "$4" = "uvc" ]; then
				run_cmd v4l2-ctl --device=${device_uvc} --list-formats-ext
				run_cmd v4l2-ctl --device=${device_uvc} --list-ctrls
			elif [ "$4" = "l" ]; then
				echo"v4l2-ctl --list-devices"
				v4l2-ctl --list-devices
			else
				camera=$(find_cis_camera) || exit
				echo "CSI camera: $camera"
				run_cmd v4l2-ctl --device="$camera" --list-formats-ext
				run_cmd v4l2-ctl --device="$camera" --list-ctrls

			fi

		elif [ "$3" = "net" ]; then
			echo "net..."
			log_separator "systemctl status systemd-networkd"
			systemctl status systemd-networkd
			log_separator "systemctl status NetworkManager"
			systemctl status NetworkManager

		elif [ "$3" = "eth" ]; then
			log_separator "ip addr show eth0"
			ip addr show eth0
			log_separator "networkctl status eth0"
			networkctl status eth0
			run_cmd --pipe fw_printenv -- grep --color=auto eth
			log_separator "ethtool eth0"
			ethtool eth0	

		elif [ "$3" = "wifi" ]; then
			echo "wifi..."
			log_separator "Wi-Fi Link Info"
			run_cmd iw dev wlan0 link
			log_separator "IP Info"
			run_cmd ip addr show wlan0
			log_separator "Wi-Fi Power Management"
			run_cmd cat /sys/bus/mmc/devices/mmc0\:0001/power/control

		elif [ "$3" = "wifip" ]; then
			echo "wifi process..."
			ps aux | grep -E --color=auto "wpa_supplicant|hostapd|dhcp"

		elif [ "$3" = "i2c" ]; then
			run_cmd /usr/share/primax-qml-tools/utility/scan-i2c.sh			
			
		elif [ "$3" = "di" ]; then
			run_cmd gpioget /dev/gpiochip0 0 1

		elif [ "$3" = "triger" ]; then
			run_cmd gpioget /dev/gpiochip0 17 70

		elif [ "$3" = "gige" ]; then
			run_cmd arv-tool-0.8 control DeviceUserID Width Height ExposureAuto ExposureTime GainAuto Gain TriggerMode TriggerSource TriggerActivation TriggerDelay LineDebouncerTime LineSelector=Line1 LineInverter LineSource StrobeEnable StrobeLineDuration StrobeLineDelay StrobeLinePreDelay

		elif [ "$3" = "lora" ]; then
			run_cmd --pipe opkg list-installed -- grep --color=auto lora

			log_step "find /usr -name '*lora_rylr993*' 2>/dev/null"
			find /usr -name '*lora_rylr993*' 2>/dev/null

			run_cmd --pipe ros2 pkg list -- grep --color=auto lora_rylr993

			run_cmd ros2 pkg executables lora_rylr993

			log_step "find /etc/udev/rules.d -name '*lora*' 2>/dev/null"
			find /etc/udev/rules.d -name '*lora*' 2>/dev/null
			log_step "ls -al /dev/lora* 2>/dev/null"
			ls -al /dev/lora*

		elif [ "$3" = "udev" ]; then
			target_dev="$4"
			if [ -z "$target_dev" ]; then
				echo "usage: aic ck udev <device>"
				echo "example: aic ck udev /dev/video0"
			else
				if [ ! -e "$target_dev" ] && [ -e "/dev/$target_dev" ]; then
					target_dev="/dev/$target_dev"
				fi

				log_separator "udev target"
				echo "$target_dev"
				log_separator "udevadm info --query=all --name=$target_dev"
				udevadm info --query=all --name="$target_dev"

				target_path=$(udevadm info -q path -n "$target_dev" 2>/dev/null)
				if [ -n "$target_path" ]; then
					log_separator "udevadm info -a -p $target_path"
					udevadm info -a -p "$target_path"
				fi
			fi

		elif [ "$3" = "rtc" ]; then
			run_cmd hwclock -r -f /dev/rtc
			run_cmd hwclock -r -f /dev/rtc1
			run_cmd hwclock -r -f /dev/rtc0

		elif [ "$3" = "ntp" ]; then
			# echo ">>>> timedatectl show-timesync --all"
			# timedatectl show-timesync --all
			# echo ">>>> timedatectl status"
			# timedatectl status
			# echo ">>>> systemctl status systemd-timesyncd"
			# systemctl status systemd-timesyncd
			log_step "timedatectl status"
			timedatectl status 2>/dev/null || true

			log_step "systemctl status chronyd"
			systemctl status chronyd --no-pager 2>/dev/null || true

			log_step "chronyc tracking"
			chronyc tracking 2>/dev/null || true

			log_step "chronyc sources -v"
			chronyc sources -v 2>/dev/null || true

			log_step "chronyc sourcestats -v"
			chronyc sourcestats -v 2>/dev/null || true

			log_step "chronyc activity"
			chronyc activity 2>/dev/null || true

			log_step "recent logs (chronyd)"
			journalctl -u chronyd -n 80 --no-pager 2>/dev/null || true

		else
			echo ""
			log_separator
			echo "hostnamectl :"
			hostnamectl
			"$primax_dir/script/slot_build_info.sh" current
			echo ""
			if [ -s "$primax_dir/misc/application_tag" ]; then
				echo "App Tag:" && cat "$primax_dir/misc/application_tag" && echo
				log_separator
			fi
			if [ "$project_string" = "amr" ]; then
				run_cmd --pipe ps aux -- grep -E --color=auto "gst|lora|motor"
			else
				run_cmd --pipe ps aux -- grep -E --color=auto "vision_box|mediamtx|fw|gst|wpa_s|hostapd"
			fi
		fi
	
	elif [ "$2" = "c" ]; then
		echo "clean..."
		rm "$primax_dir"/*.png 
		rm "$primax_dir"/*.jpg 
		rm "$primax_dir"/*.bmp
		rm /mnt/reserved/logs/*.log

		rm "$primax_dir"/*.png 


	elif [ "$2" = "rp" ]; then
		echo "run .py..."

	elif [ "$2" = "rs" ]; then
		echo "restart $3..."
		case "$3" in
			fw2|all) ;;
			*) pkill fw_watchdog.sh ;;
		esac
		
		if [ "$3" = "mtx" ]; then
			pkill mediamtx
			sleep 1
			mediamtx /etc/mediamtx/mediamtx.yml&

		elif [ "$3" = "udev" ]; then
			run_cmd udevadm control --reload-rules
			run_cmd udevadm trigger

		elif [ "$3" = "fw" ]; then
			pkill vision_box
			sleep 1
			vision_box_DualCam &

		elif [ "$3" = "fw2" ] || [ "$3" = "all" ]; then
			restart_firmware "$3" || exit 1

		elif [ "$3" = "fww" ]; then
			echo "restart fw_watchdog.sh..."
			pkill fw_watchdog.sh
			sleep 1
			fw_watchdog.sh &

		elif [ "$3" = "net" ]; then
			run_cmd systemctl restart systemd-networkd

		elif [ "$3" = "cam" ]; then
			run_cmd systemctl restart camd.service

		elif [ "$3" = "gige" ]; then
			run_cmd arv-tool-0.8 control DeviceReset

		elif [ "$3" = "utility" ]; then
			# The Python GUI is optional; the QML desktop is packaged separately.
			if [ ! -f "$primax_dir/misc/utility_gui.py" ]; then
				echo " utility_gui is not installed on this image (primax-pyqt5-tools)"
			else
				echo "/usr/bin/python3 $primax_dir/misc/utility_gui.py &"
				pkill -f utility_gui.py
				/usr/bin/python3 "$primax_dir/misc/utility_gui.py" &
			fi

		elif [ "$3" = "ntp" ]; then
			echo " Restart time sync daemon "
			systemctl restart systemd-timesyncd

		elif [ "$3" = "weston" ]; then
			echo " Restart weston"
			systemctl restart weston
		fi

	elif [ "$2" = "gst" ]; then
		setup_wayland_env || true
		cmd=()

		if [ "$3" = "usb" ] || [ "$3" = "uvc" ]; then
			echo "usb..."
			if [ "$4" = "tee" ]; then
				cmd=(
					gst-launch-1.0 -e -v v4l2src "device=$device_uvc"
					'!' image/jpeg,width=1920,height=1080,framerate=30/1
					'!' jpegdec
					'!' videoconvert
					'!' tee name=t
					'!' queue
					'!' fpsdisplaysink video-sink=waylandsink sync=false text-overlay=true t.
					'!' queue
					'!' v4l2h264enc extra-controls=cid,video_gop_size=30 capture-io-mode=dmabuf
					'!' rtspclientsink location=rtsp://localhost:8554/mystream
				)
			elif [ "$4" = "dp" ]; then
				# ---- default values ----
				DEVICE="$device_uvc"
				WIDTH=640
				HEIGHT=480
				FPS="30/1"

				# ---- now parse args AFTER dp ----
				shift 4
				for arg in "$@"; do
					case "$arg" in
						device=*)
							DEVICE="${arg#device=}"
							;;
						resolution=*)
							RES="${arg#resolution=}"
							case "$RES" in
								*x*)
									WIDTH="${RES%x*}"
									HEIGHT="${RES#*x}"
									;;
								*\**)
									WIDTH="${RES%\**}"
									HEIGHT="${RES#*\*}"
									;;
								*)
									echo "❌ Invalid resolution: $RES"
									exit 1
									;;
							esac
							;;
						fps=*)
							FPS="${arg#fps=}"
							;;
						*)
							echo "⚠️ Unknown arg: $arg"
							;;
					esac
				done
				cmd=(
					gst-launch-1.0 -e -v v4l2src "device=${DEVICE}"
					'!' "image/jpeg,width=${WIDTH},height=${HEIGHT},framerate=${FPS}"
					'!' jpegdec
					'!' videoconvert
					'!' queue
					'!' fpsdisplaysink video-sink=waylandsink sync=false text-overlay=true
				)
			else
				cmd=(
					gst-launch-1.0 -e -v v4l2src "device=$device_uvc"
					'!' image/jpeg,width=640,height=480,framerate=30/1
					'!' jpegdec
					'!' videoconvert
					'!' v4l2h264enc extra-controls=cid,video_gop_size=30 capture-io-mode=dmabuf
					'!' rtspclientsink location=rtsp://localhost:8554/mystream
				)
			fi

		elif [[ "$3" == "gige" || "$3" == "gige1" || "$3" == "gige2" ]]; then
			printf '%s...\n' "$3"
			gst_source=(gst-launch-1.0 aravissrc)
			case "$3" in
				gige1) gst_source+=(camera-name=id1) ;;
				gige2) gst_source+=(camera-name=id2) ;;
			esac

			if [ "$4" = "tee" ]; then
				cmd=(
					"${gst_source[@]}"
					'!' videoconvert
					'!' video/x-raw,format=NV12
					'!' tee name=t t.
					'!' queue
					'!' fpsdisplaysink video-sink=waylandsink sync=false text-overlay=true t.
					'!' queue
					'!' v4l2h264enc extra-controls=cid,video_gop_size=30 capture-io-mode=dmabuf
					'!' h264parse config-interval=1
					'!' rtspclientsink location=rtsp://localhost:8554/mystream
				)
			elif [[ "$3" == "gige" && "$4" == "udp" ]]; then
				cmd=(
					"${gst_source[@]}" do-timestamp=true
					'!' queue
					'!' videoconvert
					'!' videoscale
					'!' videorate
					'!' video/x-raw,format=NV12,width=1280,height=720,framerate=30/1
					'!' queue
					'!' v4l2h264enc 'extra-controls="cid,video_gop_size=10"' capture-io-mode=dmabuf
					'!' h264parse config-interval=-1
					'!' video/x-h264,stream-format=byte-stream,alignment=au
					'!' mpegtsmux
					'!' udpsink host=127.0.0.1 port=8891 sync=false async=false
				)
			elif [ "$4" = "dp" ]; then
				cmd=(
					"${gst_source[@]}"
					'!' videoconvert
					'!' video/x-raw,format=NV12,width=1536,height=1024
					'!' queue
					'!' fpsdisplaysink video-sink=waylandsink sync=false text-overlay=true
				)
			elif [ "$4" = "dp2" ]; then
				cmd=(
					"${gst_source[@]}"
					'!' videoconvert
					'!' video/x-raw,format=NV12,width=3072,height=2048
					'!' queue
					'!' fpsdisplaysink video-sink=waylandsink sync=false text-overlay=true
				)
			else
				cmd=(
					"${gst_source[@]}"
					'!' videoconvert
					'!' video/x-raw,format=NV12
					'!' queue
					'!' v4l2h264enc extra-controls=cid,video_gop_size=30 capture-io-mode=dmabuf
					'!' h264parse config-interval=1
					'!' rtspclientsink location=rtsp://localhost:8554/mystream
				)
			fi
		elif [ "$3" = "test" ]; then
			echo "test pattern..."
			
			if [ "$4" = "tee" ]; then
				cmd=(
					gst-launch-1.0 videotestsrc is-live=true pattern=smpte
					'!' video/x-raw,width=1280,height=720,framerate=30/1
					'!' videoconvert
					'!' video/x-raw,format=NV12
					'!' tee name=t t.
					'!' queue
					'!' fpsdisplaysink video-sink=waylandsink sync=false text-overlay=true t.
					'!' queue
					'!' v4l2h264enc 'extra-controls="cid,video_gop_size=10"' capture-io-mode=dmabuf
					'!' h264parse config-interval=-1
					'!' video/x-h264,stream-format=byte-stream,alignment=au
					'!' rtspclientsink location=rtsp://localhost:8554/mystream
				)
			elif [ "$4" = "udp" ]; then
				cmd=(
					gst-launch-1.0 videotestsrc is-live=true pattern=smpte
					'!' video/x-raw,width=1280,height=720,framerate=30/1
					'!' videoconvert
					'!' video/x-raw,format=NV12
					'!' queue
					'!' v4l2h264enc 'extra-controls="cid,video_gop_size=10"' capture-io-mode=dmabuf
					'!' h264parse config-interval=-1
					'!' video/x-h264,stream-format=byte-stream,alignment=au
					'!' mpegtsmux
					'!' udpsink host=127.0.0.1 port=8891 sync=false async=false
				)
			elif [ "$4" = "dp" ]; then
				cmd=(
					gst-launch-1.0 videotestsrc is-live=true pattern=smpte
					'!' video/x-raw,width=1280,height=720,framerate=30/1
					'!' videoconvert
					'!' video/x-raw,format=NV12
					'!' queue
					'!' fpsdisplaysink video-sink=waylandsink sync=false text-overlay=true
				)
			else
				cmd=(
					gst-launch-1.0 videotestsrc is-live=true pattern=smpte
					'!' video/x-raw,width=1280,height=720,framerate=30/1
					'!' videoconvert
					'!' video/x-raw,format=NV12
					'!' queue
					'!' v4l2h264enc 'extra-controls="cid,video_gop_size=10"' capture-io-mode=dmabuf
					'!' h264parse config-interval=-1
					'!' video/x-h264,stream-format=byte-stream,alignment=au
					'!' rtspclientsink location=rtsp://localhost:8554/mystream
				)
			fi

		elif [ "$3" = "png" ]; then
			camera=$(find_cis_camera) || exit
			filename="snapshot_${timestamp}.png"
			cmd=(
				gst-launch-1.0 -e v4l2src "device=$camera" num-buffers=1
				'!' video/x-raw,width=2048,height=1536
				'!' pngenc
				'!' filesink "location=${filename}"
			)

		elif [ "$3" = "jpg" ]; then
			camera=$(find_cis_camera) || exit
			filename="snapshot_${timestamp}.jpg"
			cmd=(
				gst-launch-1.0 -v v4l2src "device=$camera" num-buffers=1
				'!' queue
				'!' video/x-raw,framrate=30/1,width=2048,height=1536,format=NV12
				'!' v4l2jpegenc
				'!' queue
				'!' jpegparse
				'!' filesink "location=${filename}"
			)

		elif [ "$3" = "bmp" ]; then
			camera=$(find_cis_camera) || exit
			filename="snapshot_${timestamp}.bmp"
			cmd=(
				gst-launch-1.0 -e v4l2src "device=$camera" num-buffers=1
				'!' video/x-raw,width=2048,height=1536
				'!' bmpenc
				'!' filesink "location=${filename}"
			)

		elif [ "$3" = "mtx" ]; then
			cmd=(
				gst-launch-1.0 rtspsrc location=rtsp://localhost:8554/mystream latency=10 drop-on-latency=true
				'!' rtph264depay
				'!' h264parse
				'!' v4l2h264dec extra-controls=cid,video_gop_size=30 capture-io-mode=dmabuf
				'!' v4l2convert
				'!' video/x-raw,width=1920,height=1080
				'!' fpsdisplaysink video-sink=waylandsink sync=false
			)

		elif [ "$3" = "cis" ]; then
			echo "cis..."
			camera=$(find_cis_camera) || exit

			if [ "$4" = "tee" ]; then
				cmd=(
					gst-launch-1.0 v4l2src "device=$camera"
					'!' tee name=t t.
					'!' videoconvert
					'!' video/x-raw,format=YUY2,width=1280,height=720
					'!' queue
					'!' fpsdisplaysink video-sink=waylandsink sync=false t.
					'!' queue
					'!' v4l2h264enc extra-controls=cid,video_gop_size=30 capture-io-mode=dmabuf
					'!' h264parse config-interval=1
					'!' rtspclientsink location=rtsp://localhost:8554/mystream
				)
			elif [ "$4" = "dp" ]; then
				if [ "$5" = "1080" ]; then
					cmd=(
						gst-launch-1.0 v4l2src "device=$camera"
						'!' videoconvert
						'!' video/x-raw,width=1920,height=1080
						'!' fpsdisplaysink video-sink=waylandsink sync=false
					)
				else
					cmd=(
						gst-launch-1.0 v4l2src "device=$camera"
						'!' videoconvert
						'!' video/x-raw,width=1280,height=720
						'!' fpsdisplaysink video-sink=waylandsink sync=false
					)
				fi
			elif [ "$4" = "iq" ]; then
			cmd=(
				gst-launch-1.0 v4l2src "device=$camera"
				'!' video/x-raw,width=1280,height=720,format=YUY2
				'!' waylandsink
			)
			elif [ "$4" = "ndd" ]; then
				cmd=(
					gst-launch-1.0 v4l2src "device=$camera"
					'!' video/x-raw,width=1920,height=1080,format=NV12
					'!' waylandsink
				)
			elif [ "$4" = "hd" ]; then
				cmd=(
					gst-launch-1.0 v4l2src "device=$camera"
					'!' video/x-raw,width=1280,height=720
					'!' queue
					'!' v4l2h264enc extra-controls=cid,video_gop_size=30 capture-io-mode=dmabuf
					'!' h264parse config-interval=1
					'!' rtspclientsink location=rtsp://localhost:8554/mystream
				)
			elif [ "$4" = "1080" ]; then
				cmd=(
					gst-launch-1.0 v4l2src "device=$camera"
					'!' video/x-raw,width=1920,height=1080
					'!' queue
					'!' v4l2h264enc extra-controls=cid,video_gop_size=30 capture-io-mode=dmabuf
					'!' h264parse config-interval=1
					'!' rtspclientsink location=rtsp://localhost:8554/mystream
				)
			else
				cmd=(
					gst-launch-1.0 v4l2src "device=$camera"
					'!' video/x-raw,width=2592,height=1944
					'!' queue
					'!' v4l2h264enc extra-controls=cid,video_gop_size=30 capture-io-mode=dmabuf
					'!' h264parse config-interval=1
					'!' rtspclientsink location=rtsp://localhost:8554/mystream
				)
			fi

		fi

		if [ -z "${cmd[0]+x}" ]; then
			printf 'Unknown GStreamer mode: %s\n' "$3" >&2
			exit 1
		fi
		run_cmd "${cmd[@]}"
	
	elif [ "$2" = "cam" ]; then

		camera=$(find_cis_camera) || exit
		if [ "$3" = "reset" ]; then
			echo "reset ioctls..."
			run_cmd v4l2-ctl -d "$camera" --set-ctrl white_balance_automatic=1
			run_cmd v4l2-ctl -d "$camera" --set-ctrl auto_exposure=0
			run_cmd v4l2-ctl -d "$camera" --set-ctrl saturation=0
			run_cmd v4l2-ctl -d "$camera" --set-ctrl contrast=0
		
		elif [ "$3" = "set" ]; then
			echo "set ioctls..."
			run_cmd v4l2-ctl -d "$camera" --set-ctrl white_balance_automatic=0
			run_cmd v4l2-ctl -d "$camera" --set-ctrl auto_exposure=1
			run_cmd v4l2-ctl -d "$camera" --set-ctrl saturation=7
			run_cmd v4l2-ctl -d "$camera" --set-ctrl contrast=5
		fi

		sleep 0.5
		run_cmd v4l2-ctl -d "$camera" --list-ctrls

	elif [ "$2" = "iq" ]; then
		log_separator "IQ DB Operation"
		dir_iq="$dir_ftp/IQ_DB"
		dir_iq_new="$dir_iq/db_new"
		dir_iq_old="$dir_iq/db_origin"
		dir_iq_dev="/usr/share/mtkcam/DataSet/SQLiteModule/db"

		copy_db() (
			local src_dir="$1"
			local file_path="$2"
			local file_name="$3"
			local src_file="$src_dir/$file_path/$file_name"
			local dst_file="$dir_iq_dev/$file_path/$file_name"
			local staged_file

			echo "→ Copying: $file_name"
			echo "   From: $src_file"
			echo "   To:   $dst_file"
			exec 8<"${dir_iq_dev%/*}" || exit
			flock -x 8 || exit
			mkdir -p "${dst_file%/*}" || exit
			staged_file=$(mktemp "${dst_file}.XXXXXX") || exit
			trap 'rm -f -- "$staged_file"' EXIT
			cp -p -- "$src_file" "$staged_file" || exit
			mv -fT -- "$staged_file" "$dst_file" || exit
			sync || exit

			echo "   MD5 (src): $(md5sum "$src_file" | awk '{print $1}')"
			echo "   MD5 (dst): $(md5sum "$dst_file" | awk '{print $1}')"
			echo ""
		)

		if [ "$3" = "new" ]; then
			echo "Update to NEW DB..."
			src_base="$dir_iq_new"
		elif [ "$3" = "old" ]; then
			echo "Restore OLD DB..."
			src_base="$dir_iq_old"
		elif [ "$3" = "unzip" ]; then
			install_iq_tree "$dir_iq/db_new.zip" "$dir_iq_new" archive
			exit $?

		elif [ "$3" = "udb" ]; then
			install_iq_tree "$dir_iq/db_new.zip" "$dir_iq_dev" archive || exit
			run_cmd systemctl restart camd
			exit $?

		elif [ "$3" = "ndd2" ]; then
			curl http://localhost:8765/fw/gst/start
			sleep 3
			setprop vendor.debug.ndd.prv_ready 1
			sleep 3
			curl http://localhost:8765/fw/gst/stop
			sleep 3
			setprop vendor.debug.camera.close.manual 1
			echo "wait for 3~5 min..."
			exit 0

		elif [ "$3" = "dump" ]; then

			echo "Enable raw dump..."
			echo "check in .../data/vendor/raw/..."
			rm -rf /data/vendor/raw/
			mkdir -p /data/vendor/raw/
			setprop vendor.debug.feature.forceEnableIMGO 1
			setprop vendor.debug.p1.pureraw_dump 10
			mkdir -rf /data/vendor/p2_dump
			mkdir -p /data/vendor/p2_dump
			setprop vendor.debug.p2f.dump.enable 1
			setprop vendor.debug.p2f.dump.mode 2
			setprop vendor.debug.p2f.dump.start  5
			setprop vendor.debug.p2f.dump.count 10
			setprop vendor.debug.p2f.dump.in 15
			setprop vendor.debug.p2f.dump.out 15
			
			setprop persist.mtk.camera.log_level 5
   			setprop vendor.debug.camera.log 5
   			setprop vendor.debug.camera.ulog.level 5

			run_cmd systemctl restart camd
			echo "start streaming for 10 sec..."
			curl http://localhost:8765/fw/gst/start
			sleep 10
			echo "stop streaming..."
			curl http://localhost:8765/fw/gst/stop

			sleep 5
			setprop vendor.debug.p2f.dump.enable 1
			exit 0

		elif [ "$3" = "mae" ]; then
			if [ "$4" = "on" ]; then
				echo "Set manual AE on..."
				setprop vendor.debug.ae_mgr.enable 1
				setprop vendor.debug.ae_mgr.lock 1
				setprop vendor.debug.ae_mgr.preview.update 1
				setprop vendor.debug.ae_mgr.capture.update 1
				setprop vendor.debug.ae_mgr.shutter 16666
				setprop vendor.debug.ae_mgr.ispgain 4096
				setprop vendor.debug.ae_mgr.sensorgain 1024
			elif [ "$4" = "off" ]; then
				echo "Set manual AE off..."
				setprop vendor.debug.ae_mgr.preview.update 0
				setprop vendor.debug.ae_mgr.capture.update 0
				setprop vendor.debug.ae_mgr.lock 0
				setprop vendor.debug.ae_mgr.enable 0
			else
				echo "Set manual AE shutter=$4..."
				setprop vendor.debug.ae_mgr.shutter $4
			fi
			exit 0

		elif [ "$3" = "mawb" ]; then
			if [ "$4" = "on" ]; then
				echo "Set manual AWB on..."
				run_cmd v4l2-ctl -d /dev/csi_cam_preview --set-ctrl white_balance_automatic=0
			elif [ "$4" = "off" ]; then
				echo "Set manual AWB off..."
				run_cmd v4l2-ctl -d /dev/csi_cam_preview --set-ctrl white_balance_automatic=1
			else
				echo "Set manual AWB=$4..."
				run_cmd v4l2-ctl -d /dev/csi_cam_preview --set-ctrl white_balance_temperature=$4
			fi
			exit 0
		else
			echo "❌ Invalid argument: must be 'new' or 'old'"
			exit 1
		fi

		case "$4" in
			os)
				copy_db "$src_base" "tuning_DB/imx214_mipi_raw" "ISP_param.db" || exit
				;;
			ae)
				copy_db "$src_base" "ae" "ParameterDB_ae.db" || exit
				;;
			awb)
				copy_db "$src_base" "awb" "ParameterDB_awb.db" || exit
				;;
			tone)
				copy_db "$src_base" "tone" "ParameterDB_tone.db" || exit
				;;
			all)
				echo "Applying all DBs (os, ae, awb, tone)..."
				install_iq_tree "$src_base" "$dir_iq_dev" directory || exit
				;;
			*)
				echo "❌ Invalid DB type: use one of [os | ae | awb | tone | all]"
				exit 1
				;;
		esac

		echo "Restarting camd service..."
		systemctl restart camd || exit
		echo "✅ IQ DB operation complete."

	elif [ "$2" = "kill" ]; then

		if [ "$3" = "fw" ]; then
			pkill fw_watchdog.sh
			pkill vision_box
			pkill fw_daemon

		elif [ "$3" = "gst" ]; then
			pkill gst-launch-1.0
		fi

	elif [ "$2" = "ftp" ]; then
		run_device_ftp_command "${@:3}"

	elif [ "$2" = "uota" ]; then
		log_separator "OTA from USB"

		USB_MNT="/mnt/sda1"
		OTA_DST="/mnt/reserved/ota_images"
		SRC_OTA_DIR="$USB_MNT/ota_images"
		OTA_SUBDIR_SRC=""
		OTA_SUBDIR=""
		OTA_FILE=""
		AUTO_MODE=0

		[ "$3" = "--auto" ] && AUTO_MODE=1

		[ "$3" = "--m" ] && mkdir -p "$USB_MNT" && mount /dev/sda1 "$USB_MNT"

		# --- Check source directory ------------------------------------------------
		if [ ! -d "$SRC_OTA_DIR" ]; then
			echo "❌ ERROR: USB does not contain ota_images/"
			exit 1
		fi

		# --- Collect OTA folders ---------------------------------------------------
		OTA_LIST=$(ls -d "$SRC_OTA_DIR"/*/ 2>/dev/null)

		if [ -z "$OTA_LIST" ]; then
			echo "❌ ERROR: No OTA folders found in ota_images/"
			exit 1
		fi

		OTA_COUNT=$(echo "$OTA_LIST" | wc -w)

		# --- AUTO MODE -------------------------------------------------------------
		if [ "$AUTO_MODE" -eq 1 ]; then
			echo ">>> AUTO MODE enabled (--auto)"

			OTA_SUBDIR_SRC=$(echo "$OTA_LIST" | tr ' ' '\n' | sort -V | tail -n 1)
			OTA_NAME=$(basename "$OTA_SUBDIR_SRC")

			echo ">>> Auto-selected latest OTA folder:"
			echo "    - $OTA_NAME"
		else
			# --- INTERACTIVE MODE ---------------------------------------------------
			if [ "$OTA_COUNT" -eq 1 ]; then
				OTA_SUBDIR_SRC="$OTA_LIST"
				OTA_NAME=$(basename "$OTA_SUBDIR_SRC")
				echo ">>> Only one OTA folder found, auto-selected:"
				echo "    - $OTA_NAME"
			else
				echo
				echo ">>> Available OTA folders:"
				i=1
				for d in $OTA_LIST; do
					NAME=$(basename "$d")
					SIZE=$(du -sh "$d" 2>/dev/null | awk '{print $1}')
					TIME=$(ls -ld "$d" | awk '{print $6, $7, $8}')
					printf "  [%d] %-30s  %8s  %s\n" "$i" "$NAME" "$SIZE" "$TIME"
					i=$((i + 1))
				done

				echo
				printf "Select OTA folder number: "
				read SEL

				if ! echo "$SEL" | grep -Eq '^[0-9]+$'; then
					echo "❌ Invalid selection"
					exit 1
				fi

				i=1
				for d in $OTA_LIST; do
					if [ "$i" -eq "$SEL" ]; then
						OTA_SUBDIR_SRC="$d"
						break
					fi
					i=$((i + 1))
				done

				if [ -z "$OTA_SUBDIR_SRC" ]; then
					echo "❌ Selection out of range"
					exit 1
				fi

				OTA_NAME=$(basename "$OTA_SUBDIR_SRC")
				echo ">>> Selected OTA folder: $OTA_NAME"
			fi

			# --- Confirm -----------------------------------------------------------
			echo
			echo "⚠️  WARNING: OTA update will modify system firmware!"
			echo "    Folder : $OTA_NAME"
			printf "Proceed with OTA update? (yes/no): "
			read CONFIRM

			case "$CONFIRM" in
				yes|y|Y) ;;
				*) echo "❌ OTA update aborted by user."; exit 0 ;;
			esac
		fi

		# --- Prepare destination ---------------------------------------------------
		mkdir -p "$OTA_DST"
		rm -rf "$OTA_DST/$OTA_NAME"

		echo ">>> Copying OTA folder..."
		cp -rf "$OTA_SUBDIR_SRC" "$OTA_DST/"

		OTA_SUBDIR="$OTA_DST/$OTA_NAME"
		cd "$OTA_SUBDIR" || exit 1

		# --- Find OTA tar ----------------------------------------------------------
		OTA_FILE=$(ls *.tar 2>/dev/null | head -n 1)

		if [ -z "$OTA_FILE" ]; then
			echo "❌ ERROR: No .tar OTA package found in $OTA_SUBDIR"
			exit 1
		fi

		echo ">>> OTA file detected: $OTA_FILE"

		# --- Run OTA ---------------------------------------------------------------
		echo ">>> Running OTA update..."
		ota_update.py "$OTA_FILE"
		RET=$?

		if [ $RET -ne 0 ]; then
			echo "❌ OTA update failed (exit code $RET)"
			exit $RET
		fi

		echo "✅ OTA update completed successfully."

	elif [ "$2" = "ftp2" ]; then
			echo "update files from ftp..."

			# FTP details
			ftp_user="ftpuser"
			ftp_pass="RzcNtyyb"
			ftp_host="1.34.53.139"

			dir_ftp_remote="upload/ramen/fw"
			dir_local="/mnt/reserved"
			cd $dir_local
			wget --mirror --user="$ftp_user" --password="$ftp_pass" "ftp://$ftp_host/$dir_ftp_remote" --no-parent --cut-dirs=3

	elif [ "$2" = "do" ]; then
		run_cmd gpioset 0 3=$3 7=$3

	elif [ "$2" = "led" ]; then
		echo "led..."
		if [ "$project_string" = "g720" ]; then
			if [ -z "$3" ]; then
				echo "GPIO info:"
				echo "LED1_R = GPIO8"
				echo "LED1_G = GPIO9"
				echo "LED2_R = GPIO10"
				echo "LED2_G = GPIO11"
				echo "LED3_R = GPIO2"
				echo "LED3_G = GPIO77"
				echo ""
				echo "ls /sys/class/leds"
				ls -al /sys/class/leds
				echo ""
				echo "Run LED test..."
				for led in /sys/class/leds/status:*; do
					[ -d "$led" ] || continue
					echo "test $led"
					echo none > "$led/trigger"
					echo 1 > "$led/brightness"
					sleep 1
					echo 0 > "$led/brightness"
				done
			else
				main_cmd="$1"
				led_index="$3"
				led_state="$4"
				set -- /sys/class/leds/status:*
				if [ "$1" = "/sys/class/leds/status:*" ]; then
					echo "No status LEDs found under /sys/class/leds"
					exit 1
				fi

				case "$led_index" in
					1)
						led_red_gpio=8
						led_green_gpio=9
						;;
					2)
						led_red_gpio=10
						led_green_gpio=11
						;;
					3)
						led_red_gpio=2
						led_green_gpio=77
						;;
					*)
						echo "Usage for g720:"
						echo "$0 $main_cmd led [1|2|3] [red|green|orange|off]"
						exit 1
						;;
				esac

				led_red_path="/sys/class/leds/status:led${led_index}:red"
				led_green_path="/sys/class/leds/status:led${led_index}:green"

				if [ ! -d "$led_red_path" ]; then
					led_red_path=""
					for led_path in /sys/class/leds/*gpio${led_red_gpio}*; do
						if [ -d "$led_path" ]; then
							led_red_path="$led_path"
							break
						fi
					done
				fi
				if [ ! -d "$led_green_path" ]; then
					led_green_path=""
					for led_path in /sys/class/leds/*gpio${led_green_gpio}*; do
						if [ -d "$led_path" ]; then
							led_green_path="$led_path"
							break
						fi
					done
				fi

				if [ -z "$led_red_path" ] || [ ! -d "$led_red_path" ] || [ -z "$led_green_path" ] || [ ! -d "$led_green_path" ]; then
					echo "LED index $led_index is not available"
					exit 1
				fi

				if [ "$led_state" = "red" ]; then
					status_red=1
					status_green=0
				elif [ "$led_state" = "green" ]; then
					status_red=0
					status_green=1
				elif [ "$led_state" = "orange" ]; then
					status_red=1
					status_green=1
				elif [ "$led_state" = "off" ]; then
					status_red=0
					status_green=0
				else
					echo "Usage for g720:"
					echo "$0 $main_cmd led [1|2|3] [red|green|orange|off]"
					exit 1
				fi

				echo "control LED${led_index}_R $led_red_path -> $status_red"
				echo none > "$led_red_path/trigger"
				echo "$status_red" > "$led_red_path/brightness"
				echo "control LED${led_index}_G $led_green_path -> $status_green"
				echo none > "$led_green_path/trigger"
				echo "$status_green" > "$led_green_path/brightness"
			fi
		else
			if [ "$3" = "green" ]; then
				status_red=0
				status_green=1
			elif [ "$3" = "red" ]; then
				status_red=1
				status_green=0
			elif [ "$3" = "orange" ]; then
				status_red=1
				status_green=1
			else
				status_red=0
				status_green=0
			fi

			echo "led 1 : gpioset 0 79=$status_red 80=$status_green"
			gpioset 0 79=$status_red 80=$status_green
			sleep 0.5
			echo "led 2 : gpioset 0 81=$status_red 82=$status_green"
			gpioset 0 81=$status_red 82=$status_green
			sleep 0.5
			echo "led 3 : gpioset 0 114=$status_red 115=$status_green"
			gpioset 0 114=$status_red 115=$status_green
			sleep 0.5

			if is_visionhub ; then
				echo "led 4 : gpioset 0 116=$status_red 117=$status_green"
				gpioset 0 116=$status_red 117=$status_green
				sleep 0.5
				echo "led 5 : gpioset 0 119=$status_red 120=$status_green"
				gpioset 0 119=$status_red 120=$status_green
			fi
		fi

	elif [ "$2" = "rtc" ]; then

		log_separator "RTC devices"
		for r in /dev/rtc /dev/rtc[0-9]*; do
			[ -e "$r" ] || continue

			base=$(basename "$r")

			if [ "$base" = "rtc" ]; then
				target=$(readlink -f "$r" 2>/dev/null)
				if [ -n "$target" ]; then
					idx=$(basename "$target" | sed 's/^rtc//')
					name=$(cat /sys/class/rtc/rtc${idx}/name 2>/dev/null)
					echo "$r  ->  $(basename "$target")  ->  $name"
				else
					echo "$r  ->  (broken symlink)"
				fi
			else
				idx=$(echo "$base" | sed 's/^rtc//')
				name=$(cat /sys/class/rtc/rtc${idx}/name 2>/dev/null)
				echo "$r  ->  $name"
			fi
		done
		echo

		# ----------------------------
		# Read RTC time
		# ----------------------------
		if [ "$3" = "r" ]; then
			rtcdev="$4"

			if [ -z "$rtcdev" ] || [ "$rtcdev" = "all" ]; then
				log_separator "Read RTC time (ALL)"
				for r in /dev/rtc[0-9]*; do
					[ -e "$r" ] || continue
					run_cmd hwclock -r -f "$r"
					echo
				done
			else
				if [ ! -e "$rtcdev" ]; then
					echo "RTC device $rtcdev not found!"
					exit 1
				fi

				log_separator "Read RTC time on $rtcdev"
				run_cmd hwclock -r -f "$rtcdev"
				echo
			fi

		# ----------------------------
		# Write date to RTC
		# ----------------------------
		elif [ "$3" = "w" ]; then
			rtcdev="$4"
			setdate="$5"

			if [ -z "$rtcdev" ] || [ -z "$setdate" ]; then
				echo "Usage:"
				echo "  aic ck rtc r"
				echo "  aic ck rtc r all"
				echo "  aic ck rtc r /dev/rtcX"
				echo "  aic ck rtc w /dev/rtcX \"YYYY-MM-DD HH:MM:SS\""
				echo "  aic ck rtc w all \"YYYY-MM-DD HH:MM:SS\""
				exit 1
			fi

			if [ "$rtcdev" = "all" ]; then
				log_separator "Set RTC time on ALL RTC devices"
				echo "Target date: $setdate"

				found=0
				for dev in /dev/rtc[0-9]*; do
					[ -e "$dev" ] || continue
					found=1

					echo "--------------------------------"
					echo "Setting $dev"
					run_cmd hwclock --set --date "$setdate" -f "$dev"

					echo "Verify:"
					hwclock -r -f "$dev"
					echo
				done

				if [ "$found" -eq 0 ]; then
					echo "No RTC devices found!"
					exit 1
				fi

			else
				if [ ! -e "$rtcdev" ]; then
					echo "RTC device $rtcdev not found!"
					exit 1
				fi

				log_separator "Set RTC time on $rtcdev"
				echo "Target date: $setdate"
				run_cmd hwclock --set --date "$setdate" -f "$rtcdev"

				echo "Verify:"
				hwclock -r -f "$rtcdev"
				echo
			fi

		else
			echo "Usage:"
			echo "  aic ck rtc"
			echo "  aic ck rtc r"
			echo "  aic ck rtc r all"
			echo "  aic ck rtc r /dev/rtcX"
			echo "  aic ck rtc w /dev/rtcX \"YYYY-MM-DD HH:MM:SS\""
			echo "  aic ck rtc w all \"YYYY-MM-DD HH:MM:SS\""
			exit 1
		fi

	elif [ "$2" = "pwm" ]; then
		echo "pwm..."
		# ps aux | grep fw_daemon
		# echo "ex : aic pwm 1 50"
		# curl http://localhost:8765/fw/pwm/$3/$4

		dir_pwm="/sys/devices/platform/soc/10048000.pwm/pwm/pwmchip0"
		pwmTarget="$dir_pwm/pwm0"
		pwmPeriod=200000	# 5 kHz

		if [ "$3" = "enable" ]; then
			cd $dir_pwm
			echo 0 > /sys/class/pwm/pwmchip0/export
			# echo 1 > /sys/class/pwm/pwmchip0/export
			sleep 0.5 
			echo $pwmPeriod > $pwmTarget/period
		elif [ "$3" = "25" ]; then
			duty=$((pwmPeriod / 4))
			echo $duty > "$pwmTarget/duty_cycle"
		elif [ "$3" = "50" ]; then
			duty=$((pwmPeriod / 2))  # 50% duty
			echo $duty > "$pwmTarget/duty_cycle"
		elif [ "$3" = "100" ]; then
			duty=$pwmPeriod
			echo $duty > "$pwmTarget/duty_cycle"
		elif [ "$3" = "on" ]; then
			echo 1 > $pwmTarget/enable
		elif [ "$3" = "off" ]; then
			echo 0 > $pwmTarget/enable
		fi

	elif [ "$2" = "stress" ]; then
		echo "run stress..."
		dir_npu="$dir_ftp/stress_npu"
		if [ "$3" = "on" ]; then
			curl http://localhost:8765/fw/pwm/1/100
			if is_visionhub ; then
				curl http://localhost:8765/fw/pwm/2/100
				gst-launch-1.0 aravissrc camera-name=id1 ! videoconvert ! video/x-raw,format=NV12,width=1536,height=1024 ! queue ! fpsdisplaysink video-sink=waylandsink sync=false text-overlay=true &
				gst-launch-1.0 aravissrc camera-name=id2 ! videoconvert ! video/x-raw,format=NV12,width=1536,height=1024 ! queue ! fpsdisplaysink video-sink=waylandsink sync=false text-overlay=true &
			else
				camera=$(find_cis_camera) || exit
				gst-launch-1.0 v4l2src device="$camera" ! videoconvert ! video/x-raw,width=1280,height=720 ! fpsdisplaysink video-sink=waylandsink sync=false &
			fi
			stress-ng --cpu 8 &
			genio-stress-gpu &
			chmod 777 $dir_npu/stress_npu/stress_npu.sh
			$dir_npu/stress_npu.sh &
			
		elif [ "$3" = "off" ]; then
			pkill stress
			pkill neuronrt
			pkill gst
			curl http://localhost:8765/fw/pwm/1/0
			if is_visionhub ; then
				curl http://localhost:8765/fw/pwm/2/0
			fi
		fi

	elif [ "$2" = "pkg" ]; then
		if [ "$3" = "i" ]; then
			run_cmd opkg install $4 --force-reinstall
		fi

	elif [ "$2" = "lora" ]; then

		if [ "$3" = "r" ]; then
			band="${5:-868000000}"
			port="/dev/ttyUSB0"
			if [[ ! "$band" =~ ^[0-9]+$ ]]; then
				printf 'Invalid LoRa frequency: %s\n' "$band" >&2
				exit 1
			fi

			if is_aicamera || is_visionhub; then
				cmd=(python3 lora_tdma.py --port "$port" --robots 1-10 --band "$band" --log-calc --log-rx)
				[ "$4" = "log" ] && cmd+=(--log)
			else
				cmd=(ros2 run lora_rylr993 lora_rylr993_node --ros-args
					-p robots:=1-10 -p log_calc:=true -p log_rx:=true -p "port:=$port" -p "band:=$band")
				[ "$4" = "log" ] && cmd+=(-p log:=true)
			fi
			run_cmd "${cmd[@]}"

		elif [ "$3" = "i" ]; then
			ipk_file="lora-rylr993_0.0.1-r0_armv8a.ipk"
			run_cmd opkg install $ipk_file --force-reinstall

		elif [ "$3" = "pub" ]; then
			MSG='{"v": 2, "id": "bf54", "d": "v1QDALr//QIJgFg6"}'
			run_cmd ros2 topic pub /fleet_transmit std_msgs/msg/String "{data: '$MSG'}" -r 1

		elif [ "$3" = "sub" ]; then
			run_cmd ros2 topic echo /fleet_receive

		fi
	
	elif [ "$2" = "mc" ]; then
		if [ "$3" = "r" ]; then
			can_interface="${4:-can0}"
			if ! motor_control_share="$(ros2 pkg prefix --share motor_control_g4dual)"; then
				echo "Cannot locate motor_control_g4dual; check the installation and ROS environment" >&2
				exit 1
			fi
			motor_control_params="$motor_control_share/config/motor_control.yaml"
			if [ ! -r "$motor_control_params" ]; then
				echo "Cannot read motor-control parameters: $motor_control_params" >&2
				exit 1
			fi
			echo "Running motor control with SocketCAN enabled on $can_interface (logging enabled)"
			ros2 run motor_control_g4dual motor_control_node --log --ros-args \
				--params-file "$motor_control_params" \
				-p enable_can:=true \
				-p can_interface:="$can_interface" \
				-p rpm_resolution:=1.0 \
				-p feedback_rpm_resolution:=0.1
		elif [ "$3" = "i" ]; then
			ipk_file="motor-control-g4dual_0.1.0-r0_armv8a.ipk"
			run_cmd opkg install $ipk_file --force-reinstall
		elif [ "$3" = "en" ]; then
			run_cmd ros2 topic pub --once /enable_motors std_msgs/msg/Empty "{}"
		elif [ "$3" = "stop" ]; then
			run_cmd ros2 topic pub --once /stop_motors std_msgs/msg/Empty "{}"
		elif [ "$3" = "estop" ]; then
			if [[ "$4" = "on" || "$4" = "1" || "$4" = "true" ]]; then
				estop_value="true"
			elif [[ "$4" = "off" || "$4" = "0" || "$4" = "false" ]]; then
				estop_value="false"
			else
				echo "Usage: $0 aic mc estop {on|off}"
				exit 1
			fi
			run_cmd ros2 topic pub --once /emergency_stop std_msgs/msg/Bool "{data: $estop_value}"
		elif [ "$3" = "reset" ]; then
			run_cmd ros2 topic pub --once /reset_faults std_msgs/msg/Empty "{}"
		elif [ "$3" = "cmd" ]; then
			linear_velocity="${4:-0.0}"
			angular_velocity="${5:-0.0}"
			command_rate="${6:-10}"
			echo "Publishing cmd_vel at $command_rate Hz; press Ctrl-C to stop"
			echo "linear.x=$linear_velocity m/s angular.z=$angular_velocity rad/s"
			ros2 topic pub -r "$command_rate" /cmd_vel geometry_msgs/msg/Twist \
				"{linear: {x: $linear_velocity}, angular: {z: $angular_velocity}}"
		elif [ "$3" = "tp" ]; then
			if [ "$#" -ne 4 ]; then
				echo "Usage: $0 aic mc tp {straight|rotate|circle|square|s|cancel|status|help}" >&2
				exit 1
			fi
			case "$4" in
				straight|rotate|circle|square|s|cancel)
					echo "Requesting motor test pattern: $4; check acceptance with: $0 aic mc tp status"
					ros2 topic pub --once --qos-reliability reliable --qos-durability volatile \
						/motion_test/command std_msgs/msg/String "{data: $4}" || exit $?
					;;
				status)
					ros2 topic echo /motion_test/status std_msgs/msg/String \
						--qos-reliability reliable --qos-durability transient_local || exit $?
					;;
				help|-h|--help)
					echo "Usage: $0 aic mc tp {straight|rotate|circle|square|s|cancel|status|help}"
					echo "  straight  Forward/backward using configured distance and repetitions"
					echo "  rotate    Left/right rotation using configured angle and repetitions"
					echo "  circle    Full circles using configured radius, direction and repetitions"
					echo "  square    Four sides with stopped 90-degree corners; repeat as configured"
					echo "  s         Smooth forward S using configured length, radius and correction gains"
					echo "  cancel    Cancel the test and stop motors; re-enable before further motion"
					echo "  status    Watch the latest test state and CSV path (Ctrl-C to exit)"
					echo "  Tests require enabled motors and standstill; start commands do not enable motors."
					echo "  Normal cmd_vel takes over a test; completion leaves motors enabled."
					;;
				*)
					echo "Unknown test-pattern command: $4" >&2
					echo "Usage: $0 aic mc tp {straight|rotate|circle|square|s|cancel|status|help}" >&2
					exit 1
					;;
			esac
		elif [ "$3" = "zero" ]; then
			run_cmd ros2 topic pub --once /cmd_vel geometry_msgs/msg/Twist \
				"{linear: {x: 0.0}, angular: {z: 0.0}}"
		elif [ "$3" = "e" ]; then
			topic_type=""
			case "$4" in
				rpm) topic_name="/motor_rpm_command"; topic_type="std_msgs/msg/Float64MultiArray" ;;
				speed) topic_name="/wheel_speed_feedback"; topic_type="std_msgs/msg/Float64MultiArray" ;;
				encoder|enc) topic_name="/encoder_delta_feedback"; topic_type="std_msgs/msg/Int32MultiArray" ;;
				fault) topic_name="/motor_fault"; topic_type="std_msgs/msg/UInt32MultiArray" ;;
				odom) topic_name="/odom"; topic_type="nav_msgs/msg/Odometry" ;;
				diag|diagnostics) topic_name="/diagnostics"; topic_type="diagnostic_msgs/msg/DiagnosticArray" ;;
				joint|joints) topic_name="/joint_states"; topic_type="sensor_msgs/msg/JointState" ;;
				/*) topic_name="$4" ;;
				*)
					echo "Usage: $0 aic mc e {rpm|speed|encoder|fault|odom|diag|joint|/topic}"
					exit 1
					;;
			esac
			echo "Watching $topic_name: latest message only (Ctrl-C to exit)"
			# Keep one subscription; redraw only after a complete YAML message.
			PYTHONUNBUFFERED=1 ros2 topic echo "$topic_name" ${topic_type:+"$topic_type"} | python3 -u -c '
import sys

message = []
try:
    for line in sys.stdin:
        if line.strip() == "---":
            sys.stdout.write("\033[H\033[2J" + sys.argv[1] + " (Ctrl-C to exit)\n" + "".join(message))
            sys.stdout.flush()
            message.clear()
        else:
            message.append(line)
except KeyboardInterrupt:
    pass
' "$topic_name"
		elif [ "$3" = "info" ]; then
			run_cmd ros2 node info /motor_control
		elif [ "$3" = "param" ]; then
			run_cmd ros2 param dump /motor_control
		elif [ "$3" = "list" ]; then
			log_separator "Nodes"
			ros2 node list
			log_separator "Topics"
			ros2 topic list
			log_separator "Services"
			ros2 service list
		elif [ "$3" = "can" ]; then
			can_interface="${4:-can0}"
			run_cmd ip -details -statistics link show "$can_interface"
		else
			echo "Motor-control commands:"
			echo "  Control events publish once; check results with: $0 aic mc e diag"
			echo "  $0 aic mc r [interface]             Run with SocketCAN enabled"
			echo "  $0 aic mc i                         Reinstall the motor-control IPK"
			echo "  $0 aic mc en                        Enable motors"
			echo "  $0 aic mc stop                      Stop motors"
			echo "  $0 aic mc estop {on|off}            Set or release emergency stop"
			echo "  $0 aic mc reset                     Reset latched motor faults"
			echo "  $0 aic mc cmd <linear> <angular> [rate_hz]"
			echo "  $0 aic mc zero                      Publish one zero-velocity command"
			echo "  $0 aic mc tp {straight|rotate|circle|square|s|cancel} Run or cancel a test pattern"
			echo "  $0 aic mc tp status                 Watch test status and CSV path"
			echo "  $0 aic mc tp help                   Show test-pattern usage"
			echo "  $0 aic mc e {rpm|speed|encoder|fault|odom|diag|joint|/topic}"
			echo "  $0 aic mc info                      Show motor node interfaces"
			echo "  $0 aic mc param                     Dump motor node parameters"
			echo "  $0 aic mc list                      List ROS nodes, topics, and services"
			echo "  $0 aic mc can [interface]           Show SocketCAN status/statistics"
		fi

	elif [ "$2" = "orbbec" ]; then
		orbbec_ros_env
		# Manual launch USB defaults for Atom. Use "r all" for robot configuration.
		orbbec_cam="${4:-camera_front_up}"
		case "$orbbec_cam" in
			camera_front_down) orbbec_launch="gemini_ew.launch.py"; orbbec_usb="3-1.2.1" ;;
			camera_rear_down)  orbbec_launch="gemini_ew.launch.py"; orbbec_usb="3-1.1.1" ;;
			camera_front_up)   orbbec_launch="astra.launch.py";     orbbec_usb="1-1.3" ;;
			camera_rear_up)    orbbec_launch="astra.launch.py";     orbbec_usb="4-1.4.1" ;;
			*) orbbec_launch=""; orbbec_usb="" ;;
		esac

		if [ "$3" = "r" ]; then
			if [ "$orbbec_cam" != "all" ] && [ -z "$orbbec_launch" ]; then
				echo "Usage: $0 aic orbbec r {camera_front_down|camera_rear_down|camera_front_up|camera_rear_up|all}" >&2
				exit 1
			fi
			stop_orbbec_cameras || exit 1
			if [ "$orbbec_cam" = "all" ]; then
				run_cmd ros2 launch wheeltec_nav2 camera_switch_launch.py
			else
				run_cmd ros2 launch orbbec_camera "$orbbec_launch" \
					camera_name:="$orbbec_cam" usb_port:="$orbbec_usb" device_num:=4 \
					flip_depth:=false point_cloud_qos:=sensor_data
			fi
		elif [ "$3" = "stop" ]; then
			stop_orbbec_cameras || exit 1
		elif [ "$3" = "i" ]; then
			for ipk_file in orbbec-camera-msgs_0.0.2-r0_armv8a.ipk orbbec-camera_0.0.2-r0_armv8a.ipk; do
				run_cmd opkg install $ipk_file --force-reinstall
			done
		elif [ "$3" = "ck" ]; then
			run_cmd --pipe opkg list-installed -- grep --color=auto orbbec
			run_cmd ros2 pkg prefix orbbec_camera
			log_step "lsusb -d 2bc5: (Orbbec USB devices)"
			lsusb -d 2bc5: 2>/dev/null || echo "lsusb not available"
			run_cmd --pipe ps aux -- grep -E --color=auto "camera_container|orbbec"
		elif [ "$3" = "list" ]; then
			log_separator "Nodes"
			ros2 node list | grep -E "camera_" || true
			log_separator "Topics"
			ros2 topic list | grep -E "camera_|depth|points" || true
		elif [ "$3" = "hz" ]; then
			if [ -z "$4" ]; then
				echo "Usage: $0 aic orbbec hz <topic>   (see: $0 aic orbbec list)" >&2
				exit 1
			fi
			run_cmd ros2 topic hz "$4"
		elif [ "$3" = "param" ]; then
			run_cmd ros2 param dump "/$orbbec_cam/$orbbec_cam"
		elif [ "$3" = "leg" ] || [ "$3" = "legfilter" ] || [ "$3" = "filter" ]; then
			flag=enable_chair_leg_detection
			[ "$3" = leg ] || flag=enable_chair_leg_filter
			case "${4:-get}" in
				camera_*) action="${5:-get}" ;;
				*)
					[ "$#" -le 4 ] || { echo "Expected [camera] [get|on|off]" >&2; exit 1; }
					orbbec_cam=camera_front_up
					action="${4:-get}"
					;;
			esac
			node="/$orbbec_cam/$orbbec_cam"
			case "$action" in
				get) run_cmd ros2 param get --no-daemon --spin-time 3 "$node" "$flag" ;;
				on|true) run_cmd ros2 param set --no-daemon --spin-time 3 "$node" "$flag" true ;;
				off|false) run_cmd ros2 param set --no-daemon --spin-time 3 "$node" "$flag" false ;;
				*) echo "Expected get, on or off" >&2; exit 1 ;;
			esac
		elif [ "$3" = "utility" ]; then
			if [ -n "$4" ]; then
				orbbec_utility --sn "$4" || exit 1
			else
				orbbec_utility || exit 1
			fi
		elif [ "$3" = "reload" ]; then
			orbbec_utility reload || exit 1
		else
			echo "Orbbec camera commands:"
			echo "  <camera> = camera_front_up(default)|camera_front_down|camera_rear_down|camera_rear_up"
			echo "  $0 aic orbbec r [<camera>|all]      Stop running camera launches, then launch one camera"
			echo "                                      or all via camera_switch_launch.py"
			echo "  $0 aic orbbec stop                  Stop node_manager's and manual camera launches"
			echo "                                      (use reload to restore managed cameras)"
			echo "  $0 aic orbbec i                     Reinstall orbbec-camera-msgs + orbbec-camera IPKs"
			echo "  $0 aic orbbec ck                    Check installed IPKs, USB devices, running processes"
			echo "  $0 aic orbbec list                  List camera nodes and topics"
			echo "  $0 aic orbbec hz <topic>            Show topic rate"
			echo "  $0 aic orbbec param [<camera>]      Dump camera node parameters"
			echo "  $0 aic orbbec utility [serial]      Open installed GUI, restore managed cameras on exit"
			echo "  $0 aic orbbec reload                Reload managed cameras via node_manager"
			echo "  $0 aic orbbec leg [on|off|get]        Chair-leg detection (camera_front_up)"
			echo "  $0 aic orbbec legfilter [on|off|get]  Leg shape filter (camera_front_up)"
		fi

	fi

	;;
# use systemd-networkd
# not use NetworkManager
eth0)
	if [ "$2" = "static" ]; then
		subnet="${3:-1}"
		if [[ ! "$subnet" =~ ^[0-9]{1,3}$ ]] || (( 10#$subnet > 255 )); then
			printf 'Invalid subnet number: %s\n' "$subnet" >&2
			exit 1
		fi
		lan="192.168.$((10#$subnet))"
		network_config="/etc/systemd/network/00-eth0.network"

		(
			staged_config=$(mktemp "${network_config}.XXXXXX") || exit
			trap 'rm -f -- "$staged_config"' EXIT
			if [ -e "$network_config" ]; then
				cp -p -- "$network_config" "$staged_config" || exit
				awk '
					/^[[:space:]]*\[[^]]+\]/ { in_network = ($0 ~ /^[[:space:]]*\[Network\][[:space:]]*$/) }
					!in_network { print }
				' "$network_config" > "$staged_config" || exit
			else
				chmod 644 "$staged_config" || exit
			fi
			printf '[Network]\nAddress=%s.99/24\nGateway=%s.1\nDNS=8.8.8.8\n' "$lan" "$lan" >> "$staged_config" || exit
			mv -f -- "$staged_config" "$network_config" || exit
			printf 'Set static IP to %s.99 in %s\n' "$lan" "$network_config"
		)

	elif [ "$2" = "dhcp" ]; then
		echo "reset to dhcp..."
		sed -i '/^\[Network\]/,/^$/d' /etc/systemd/network/00-eth0.network
	
	elif [ "$2" = "e" ]; then
		run_cmd nano /etc/systemd/network/00-eth0.network

	elif [ "$2" = "c" ]; then
		run_cmd ip addr flush dev eth0

	elif [ "$2" = "r" ]; then
		run_cmd systemctl restart systemd-networkd

	else
		log_separator "ip addr show eth0"
		ip addr show eth0
		log_separator "cat /etc/systemd/network/00-eth0.network"
		cat /etc/systemd/network/00-eth0.network
	fi
	;;

# Test via restful API
tv)
	echo "call vision_box..."
	url="http://localhost:9876/fw/$2"
	run_cmd curl $url
	;;
tt|tf)
	echo "call fw_daemon..."
	url="http://localhost:8765/fw/$2"
	run_cmd curl $url
	;;

# system related 
sys)
	if [ "$2" = "service" ]; then
		log_separator "Service info"
		systemctl list-unit-files --type=service --state=enabled
	elif [ "$2" = "info" ]; then
		log_separator "System info"
		log_separator "Ubuntu version ( cat /etc/os-release )"
		cat /etc/os-release
		log_separator "Kernel version ( uname -a )"
		uname -a
		log_separator "CPU info ( lscpu )"
		lscpu
		log_separator "CPU frequency"
		for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq; do echo "$f: $(cat $f)"; done
		log_separator "Memory info ( free -mh )"
		free -mh
		log_separator "Partition info ( lsblk -p -o NAME,SIZE,TYPE,FSTYPE,PARTLABEL,MOUNTPOINTS )"
		lsblk -p -o NAME,SIZE,TYPE,FSTYPE,PARTLABEL,MOUNTPOINTS
		log_separator "Disk info ( df -h --total )"
		df -h --total
		run_cmd --pipe ps -eLo pid,tid,psr,pcpu,comm --sort=-pcpu -- head -30
	elif [ "$2" = "users" ]; then
		# awk -F: '{ print $1}' /etc/passwd
		log_separator "online User"
		w

		# list normal users
		log_separator "User range"
		run_cmd grep -E '^UID_MIN|^UID_MAX' /etc/login.defs
		log_separator "User info"
		log_step "getent passwd {1000..60000}"
		getent passwd {1000..60000}

	elif [ "$2" = "user" ]; then
		id -nG $3

	elif [ "$2" = "cpu" ]; then
		watch -n 1 'for f in /sys/devices/system/cpu/cpu*/cpufreq/scaling_cur_freq; do echo "$f: $(cat $f)"; done'	
	else
		echo "param 3 not match"
		exit -1
	fi
	;;

srm)
	echo "set route metric..."
    if [ $# -lt 3 ]; then
        echo "Usage: $0 srp <lan_id> <metric>"
        exit 1
    fi

    lan_id="$2"
    metric="$3"
    iface="eth0"
    gateway="192.168.${lan_id}.1"

    echo "Setting default route via $gateway on $iface with metric $metric"
    # Remove existing default route for this gateway+iface if present
    ip route del default via "$gateway" dev "$iface" 2>/dev/null
    # Add new default route
    ip route add default via "$gateway" dev "$iface" metric "$metric"
	;;

# gedit
ge)
	if [ "$2" = "x" ]; then
		cd $xDir
		gedit x.sh
	elif [ -n "$2" ]; then
		gedit $2
	else
		echo "param 2 not match"
		exit -1
	fi
	;;

# vs code
code)
	if [ "$2" = "x" ]; then
		code $xDir/x.sh
	elif [ "$2" = ".rc" ]; then
		code ~/.bashrc
	elif [ "$2" = "s" ]; then
		code $xDir/s.sh
	elif [ -n "$2" ]; then
		echo "do nothing"
	else
		echo "param 2 not match"
		exit -1
	fi
	;;

# rename project
rename)

	if [ ! -n "$2" ] || [ ! -n "$3" ]; then
		echo "param 3 & 4 shoud not be null"
		exit -1
	fi

	if [ "$4" == "1" ]; then
		echo "step 1 : rename file content"
		find . -name "*.*" -type f -exec sed -i "" "s/$2/$3/g" {} \; 
	elif [ "$4" == "2" ]; then
		echo "step 2 : rename file name"
		find . -name "*$2*" -type f -exec rename "s/$2/$3/g" {} \; 	
	elif [ "$4" == "3" ]; then
		echo "step 3 : rename directory name"
		find . -name "*$2*" -type d -exec rename "s/$2/$3/g" {} \; 
	else
		echo "step 1 : rename file content"
		find . -name "*.*" -type f -exec sed -i "" "s/$2/$3/g" {} \; 
		echo "step 2 : rename file name"
		find . -name "*$2*" -type f -exec rename "s/$2/$3/g" {} \; 
		echo "step 3 : rename directory name"
		find . -name "*$2*" -type d -exec rename "s/$2/$3/g" {} \; 
	fi
	;;

# ftp
ftp)
	if ( is_aicamera || is_visionhub ) && [[ "$2" == "sync" || "$2" == "up" || "$2" == "all" ]]; then
		run_device_ftp_command "${@:2}"
	elif [ "$2" = "restart" ]; then
		service vsftpd restart
		sleep 1
		service vsftpd status
	elif [ "$2" = "status" ]; then
		service vsftpd status
	elif [ "$2" = "stop" ]; then
		service vsftpd stop
	elif [ "$2" = "d+g" ]; then
		# add group access for some dir
		echo "ex : sudo setfacl -Rdm g:SAC_EE:rwx DirName/"
		run_cmd sudo setfacl -Rdm g:$4:rwx $3
	elif [ "$2" = "user+" ]; then
		if [ -n "$3" ]; then
			if [ "$4" = "sidee" ]; then
				# SAC EE team group
				sudo useradd  -m $3 -g "SAC_EE" -s /bin/bash
			elif [ "$4" = "sidme" ]; then
				# SAC ME team group
				sudo useradd  -m $3 -g "SAC_ME" -s /bin/bash
			elif [ "$4" = "all" ]; then
				# all ftp available group
				sudo useradd  -m $3 -G "SAC_EE,SAC_ME,SAC_SW,docker" -s /bin/bash
			elif [ "$4" = "sidsw" ]; then
				# SAC SW team group for default
				sudo useradd  -m $3 -g "SAC_SW" -s /bin/bash
				sudo usermod -aG docker $3
			else
				# CCPSW team group for default
				sudo useradd  -m $3 -g "CCP" -s /bin/bash
				sudo usermod -aG docker $3
			fi
			echo "$3:$3" | sudo chpasswd
			sudo chage -d 0 $3
			sudo chage -l $3 | head -n 3
		else
			echo "param 3 needed"
		fi
	elif [ "$2" = "user-" ]; then
		sudo userdel -r $3
elif [ "$2" = "user+g" ]; then
		sudo usermod -aG $3 $4
	elif [ "$2" = "config" ]; then
		code /etc/vsftpd.conf
	else
		echo "param 2 not match"
		exit -1
	fi
	;;

date)

	if [ "$2" = "+8" ]; then
		timedatectl set-timezone Asia/Singapore
	else
		timedatectl set-ntp yes
		date
	fi
	;;

# logout
logout)
	gnome-session-quit
	;;

# file manager
cd)
	echo "XDG_CURRENT_DESKTOP:$XDG_CURRENT_DESKTOP" 
	if [  "$XDG_CURRENT_DESKTOP" = "KDE" ]; then
			dolphin $2
		elif [ "$XDG_CURRENT_DESKTOP" = "ubuntu:GNOME" ]; then
			nautilus $2
		else
			echo "param 2 not match"
			exit -1
		fi
	;;

# chown
chown)
	if [ -n "$2" ]; then
		if [ "$2" = "all" ]; then
			sudo chown -R nobody:nogroup .
		else
			sudo chown nobody:nogroup $2
		fi
	fi
	;;

# zip
zip)
    # $2 must exist
    if [ -z "$2" ]; then
        echo "❗ Missing target path (arg 2)"
        echo "Usage: $0 zip <folder/file> [output_name] [bz2|zip|gz]"
        exit 1
    fi

    # default output name if $3 is empty
    if [ -z "$3" ]; then
        # strip trailing slash & extract base name
        out="$(basename "${2%/}")"
    else
        out="$3"
    fi

    # default type = gzip if no $4
    type="$4"

    # === bz2 ===
    if [ "$type" = "bz2" ]; then
        log_step "bz2 $2 to $out.tar.bz2"
        run_cmd tar -jcvf "$out.tar.bz2" "$2"

    # === zip ===
    elif [ "$type" = "zip" ]; then
        log_step "zip $2 to $out.zip"
        run_cmd zip -r "$out.zip" "$2"

    # === default: gzip ===
    else
        log_step "gzip $2 to $out.tar.gz"
        run_cmd tar -zcvf "$out.tar.gz" "$2"
    fi
	;;
unzip)
	log_step "unzip file: $2"

	if [[ "$2" == *.tar.gz || "$2" == *.tgz ]]; then
		run_cmd tar -zxvf "$2"
	elif [[ "$2" == *.tar.bz2 || "$2" == *.tbz || "$2" == *.tbz2 ]]; then
		run_cmd tar -jxvf "$2"
	elif [[ "$2" == *.7z ]]; then
		if command -v 7z >/dev/null 2>&1; then
			run_cmd 7z x "$2"
		elif command -v 7zr >/dev/null 2>&1; then
			run_cmd 7zr x "$2"
		elif command -v 7za >/dev/null 2>&1; then
			run_cmd 7za x "$2"
		else
			echo "No 7z extractor found. Install p7zip (7z/7zr/7za)."
			exit 1
		fi
	elif [[ "$2" == *.zip ]]; then
		run_cmd unzip "$2"
	else
		echo "Unsupported file format: $2"
	fi
	;;

# chmod
chmod)
	if [ -n "$2" ]; then
		if [ "$2" = "all" ]; then
			if [ "$3" = "4" ]; then
				run_cmd sudo chmod -R 444 .
			elif [ "$3" = "6" ]; then
				run_cmd sudo chmod -R 666 .
			else
				run_cmd sudo chmod -R 777 .
			fi
		else
			if [ "$3" = "4" ]; then
				run_cmd sudo chmod -R 444 "$2"
			elif [ "$3" = "6" ]; then
				run_cmd sudo chmod -R 666 "$2"
			else
				run_cmd sudo chmod -R 777 "$2"
			fi
		fi
	fi
	;;

# ssh
ssh)
	if [ "$2" = "status" ]; then
		service sshd status

	elif [ "$2" == "wt" ]; then
		# wheeltech
		if [ "$3" = "r" ]; then
			ssh -Y root@$wheeltec_ip
		else
			run_cmd ssh -Y wheeltec@$wheeltec_ip
		fi
		
	else
		echo "param 2 not match"
		exit -1
	fi
	;;

# scp
scp)

	if [ "$2" = "up" ]; then

		if [ "$3" = "mac" ]; then
		# upload to MAC PC

			path_to_upload="$4"
			if [ -z "$path_to_upload" ]; then
				echo "Error: No file or directory specified to upload."
				exit 1
			fi

			abs_path="$(readlink -f "$path_to_upload")"
			if [ ! -e "$abs_path" ]; then
				echo "Error: File or directory not found: $abs_path"
				exit 1
			fi

			# my MAC M2
			host_PC="MAC206554.local"
			user_PC="test"              # your Mac username
			dir_PC="/Users/test/Downloads"

			echo "Uploading $abs_path to $user_PC@$host_PC:$dir_PC ..."

			# Use scp to transfer file or directory. Some embedded scp builds do not support -O.
			scp -r -o StrictHostKeyChecking=no "$abs_path" "${user_PC}@${host_PC}:${dir_PC}/"
			if [ $? -eq 0 ]; then
				echo "Upload successful!"
			else
				echo "Upload failed!"
				exit 1
			fi
		fi
	fi
	;;

# docker
dk)

	if [ "$2" = "i" ]; then
		# image related
		if  [ "$3" = "ins" ]; then
			#inspect volume
			log_separator "docker volume inspect 'Volume Name'"
			docker volume inspect $4
		elif  [ "$3" = "rm" ]; then
			log_separator "docker image rm $4"
			docker image rm $4
		else
			# list images
			log_separator "docker image ls"
			docker image ls
		fi

	elif [ "$2" = "c" ]; then
		# container related
		if  [ "$3" = "ins" ]; then
			log_separator "docker inspect 'container id'"
			docker inspect $4
		elif  [ "$3" = "stop" ]; then
			log_separator "docker container stop 'Container ID'"
			docker container stop $4
		elif  [ "$3" = "rm" ]; then
			log_separator "docker container rm 'Container ID'"
			
			# remove all stoped container
			docker rm $(docker ps -a -q) 

			docker container rm -f $4
		else
			# list containers
			log_separator "docker container ls"
			docker container ls
		fi
		
	elif [ "$2" = "v" ]; then

		if  [ "$3" = "ins" ]; then
			#inspect valume
			log_separator "docker volume inspect 'Volume Name'"
			docker volume inspect $4
		elif  [ "$3" = "rm" ]; then
			# inspect valume
			log_separator "docker volume rm 'Volume Name'"
			docker volume rm -f $4
		else
			log_separator "docker volume ls"
			docker volume ls
		fi

	elif [ "$2" = "bash" ]; then

		if [ -n "$3" ]; then
			log_separator "docker exec -it $3 bash"
			docker exec -it $3 bash
		else
			echo ">> container ID needed!"
			log_separator "docker container ls"
			docker container ls
		fi

	elif [ "$2" = "clean" ]; then

		if [ "$3" = "all" ]; then
			# remove all stopped containers, all dangling images, all unused volumes, and all unused networks
			log_separator "docker system prune --volumes"
			# docker system prune
			docker system prune --volumes

		elif  [ "$3" = "i" ]; then
			# remove image
			if [ -n "$4" ]; then
				log_separator "docker image rm $4"
				docker image rm $4

				# >> To remove all images which are not referenced by any existing container
				# docker image prune -a 
			else
				log_separator "docker image ls"
				docker image ls
			fi
		else
			echo "Param 3 not match" 
		fi
	else
		echo "param 2 not match"
		exit -1
	fi
	;;

# docker-compose
dkc)
	if [ -n "$3" ]; then
		if [ "$2" = "up" ]; then
			log_separator "docker-compose -f $3 up"
			# docker-compose -f $3 up -d
			docker-compose -f $3 up
		elif [ "$2" = "down" ]; then
			log_separator "docker-compose -f $3 up"
			docker-compose -f $3 down
		elif [ "$2" = "r" ]; then
			log_separator "docker-compose -f $3 up"
			docker-compose -f $3 down
			docker-compose -f $3 up -d
		else
			log_separator "docker-compose donothing"
		fi
	else
		if [ "$2" = "up" ]; then
			log_separator "docker-compose"
			docker-compose up -d
		elif [ "$2" = "down" ]; then
			docker-compose down
		elif [ "$2" = "r" ]; then
			docker-compose down
			docker-compose up -d
		else
			log_separator "docker-compose donothing"
		fi
	fi
	;;

# update x
ux)
    REPO=~/OSPath
    BRANCH="main"
    REMOTE="origin"

    if [ ! -d "$REPO/.git" ]; then
        echo "[UX] shallow cloning OSPath"
        git clone --depth 1 https://github.com/graygray/OSPath.git "$REPO"
    else
        echo "[UX] updating OSPath"
        if ! git -C "$REPO" fetch "$REMOTE" "$BRANCH"; then
            echo "[UX] fetch failed"
            exit 1
        fi

        LOCAL=$(git -C "$REPO" rev-parse HEAD)
        REMOTE_HEAD=$(git -C "$REPO" rev-parse "$REMOTE/$BRANCH")

        if [ "$LOCAL" = "$REMOTE_HEAD" ] && git -C "$REPO" diff --quiet && git -C "$REPO" diff --cached --quiet && [ -z "$(git -C "$REPO" ls-files --others --exclude-standard)" ]; then
            echo "[UX] already up to date"
        else
            echo "[UX] discarding local changes and syncing to $REMOTE/$BRANCH"
            if ! git -C "$REPO" reset --hard "$REMOTE/$BRANCH"; then
                echo "[UX] reset failed"
                exit 1
            fi
            if ! git -C "$REPO" clean -fd; then
                echo "[UX] clean failed"
                exit 1
            fi
        fi
    fi

    chmod 755 "$REPO/AICamera/x.sh"
	;;

# find content
grep)
	grep -r $2 .
	;;

# find
find)
	run_cmd find . -name "$2"
	;;

size)
    
    # must have a target path
    if [ -z "$2" ]; then
        echo "❗ No target specified!"
        echo "Usage: $0 size <path> [d|m <depth>]"
        exit 1
    fi
    
    # === List directory size (one level) ===
    if [ "$3" == "d" ]; then
        run_cmd --pipe sudo du -h --max-depth=1 "$2" -- sort -h
        exit $?
    fi
    
    # === Max depth mode (m) ===
    if [ "$3" == "m" ] && [ -n "$4" ] && [[ "$4" =~ ^[0-9]+$ ]]; then
        run_cmd --pipe sudo du -h --max-depth="$4" "$2" -- sort -h
        exit $?
    fi
    
    # === Default: summary only (file or folder size) ===
    run_cmd sudo du --no-dereference -sh "$2"
	;;

# tree -L3
tree)
	run_cmd tree -L 3 $2
	;;

# format and mount disk
df)
	fs_type="$2"
	device="$3"

	if [ "$#" -lt 3 ] || [ "$#" -gt 4 ] || [[ "$device" != /dev/* ]] || [ "$(lsblk -dn -o TYPE "$device" 2>/dev/null)" != "part" ] ||
	   { [ "$fs_type" != "ext4" ] && [ "$fs_type" != "fat32" ] && [ "$fs_type" != "vfat" ]; }; then
		echo "Usage: $0 df <ext4|fat32|vfat> <partition> [mount_point]" >&2
		echo "  partition: required, e.g. /dev/sda1" >&2
		echo "  mount_point: optional, defaults to /mnt/<partition name>" >&2
		echo "Example: $0 df ext4 /dev/sda1 /mnt/sda1" >&2
		exit 1
	fi
	mount_point="${4:-/mnt/$(basename "$device")}"

	echo "what to do..."
	echo "device: $device"
	echo "filesystem: $fs_type"
	echo "mount point: $mount_point"

	if [ "$fs_type" == "ext4" ] ; then
		echo "umount $mount_point"
		if mountpoint -q "$mount_point"; then umount "$mount_point" || exit 1; fi
		run_cmd mkfs.ext4 -F -L USBDISK "$device" || exit 1
		run_cmd mkdir -p "$mount_point"
		run_cmd mount -o noatime "$device" "$mount_point" || exit 1
		run_cmd lsblk -f
		run_cmd df -h "$mount_point"
	elif [ "$fs_type" == "fat32" ] || [ "$fs_type" == "vfat" ] ; then
		echo "umount $mount_point"
		if mountpoint -q "$mount_point"; then umount "$mount_point" || exit 1; fi
		run_cmd mkfs.vfat -F 32 -n USBDISK "$device" || exit 1
		run_cmd mkdir -p "$mount_point"
		run_cmd mount "$device" "$mount_point" || exit 1
		run_cmd lsblk -f
		run_cmd df -h "$mount_point"
	fi
	;;

c)
	echo "clear ..."
	clear
	;;
esac

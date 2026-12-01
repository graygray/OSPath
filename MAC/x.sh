
#!/usr/bin/env bash

xDir=~/OSPath/MAC

# Loop through all parameters passed to the script
echo "xDir = $xDir"
echo "param 0: $0"
i=1
for arg in "$@"; do
    echo "param $i: $arg"
    ((i++))
done

currentDateTime=`date "+%m%d%H%M"`

# STM32CubeIDE LiveWatch expressions
live_current="/Users/test/STM32CubeIDE/workspace_2.2.0/.metadata/.plugins/com.st.stm32cube.ide.mcu.livewatch/saved_expr.dat"
live_dir="/Users/test/Work/Prj_stm/Test_H503RB/docs/ide_liveview"

# dell server
dell_host_bonjour="TM205462.local"
ip_dellServer="10.1.13.207"

# ai camera/box/amr
ip_aicamera="aicamera-0687.local"
ip_visionhub="visionhub-f015.local"
# ip_aibox="aibox-17ad.local"
ip_aibox="aibox-0685.local"
ip_amr="192.168.1.179"
# ip_amr="ATOM-5a6b"
ip_testDevice1="aicamera-17ad.local"
ip_testDevice2="genio-720-evk-ufs.local"

# nfs
if [ "$1" = "nfs" ] ; then
	echo "========== NFS =========="
	cd ~
	if [ "$2" = "+" ] ; then
		mount -t nfs -o nolock 10.1.13.207:/mnt/disk2/yocto_build_folder/gray DellServer/yocto_build_folder
		mount -t nfs -o nolock 10.1.13.207:/home/gray.lin DellServer/home
	
	elif [ "$2" = "-" ] ; then
		umount DellServer/yocto_build_folder
		umount DellServer/home
	fi

fi

# -----------------------------
# helper
# -----------------------------
stm_live_list() {
	local tag="$1"
	local pattern="saved_expr_*.dat"

	if [ -n "$tag" ]; then
		pattern="saved_expr_${tag}*.dat"
	fi

	echo "==============================="
	echo "STM LiveWatch Backups"
	echo "Dir: $live_dir"
	echo "==============================="

	if [ ! -d "$live_dir" ]; then
		echo "[ERROR] Backup directory not found: $live_dir"
		return 1
	fi

	if ! ls -1t "$live_dir"/$pattern >/dev/null 2>&1; then
		echo "No backups found${tag:+ for TAG=$tag}."
		return 1
	fi

	ls -1t "$live_dir"/$pattern 2>/dev/null | sed 's#.*/##'
}

stm_live_save() {
	local tag="$1"
	local live_backup=""

	if [ -z "$tag" ]; then
		echo "[ERROR] Missing TAG"
		echo "Usage: $0 stm live save <TAG>"
		return 1
	fi

	live_backup="$live_dir/saved_expr_${tag}.dat"
	echo "[STM] Saving backup..."
	echo "  FROM: $live_current"
	echo "  TO  : $live_backup"

	if [ ! -f "$live_current" ]; then
		echo "[ERROR] LiveWatch file not found!"
		return 1
	fi

	mkdir -p "$live_dir" || return 1
	cp -f "$live_current" "$live_backup"
}

stm_live_load() {
	local tag="$1"
	local live_backup=""

	if [ -z "$tag" ]; then
		echo "[ERROR] Missing TAG"
		echo "Usage: $0 stm live load <TAG>"
		return 1
	fi

	# Accept the standard saved_expr_<TAG>.dat name and timestamped variants.
	live_backup=$(ls -1t "$live_dir"/saved_expr_"$tag"*.dat 2>/dev/null | head -n 1)

	if [ -z "$live_backup" ]; then
		echo "[ERROR] No backup found for TAG=$tag"
		return 1
	fi

	echo "[STM] Loading backup..."
	echo "  FROM: $live_backup"
	echo "  TO  : $live_current"
	mkdir -p "$(dirname "$live_current")" || return 1
	cp -f "$live_backup" "$live_current"
}

ssh_connect() {
	local host="$1"
	local user="$2"
	local password="$3"
	local ssh_opts=(-o StrictHostKeyChecking=accept-new)

	echo "ssh-keygen -R $host"
	ssh-keygen -R "$host"

	if [ -n "$password" ]; then
		echo "sshpass -p '$password' ssh ${ssh_opts[*]} ${user}@${host}"
		sshpass -p "$password" ssh "${ssh_opts[@]}" "${user}@${host}"
	else
		echo "ssh ${ssh_opts[*]} ${user}@${host}"
		ssh "${ssh_opts[@]}" "${user}@${host}"
	fi
}

scp_transfer() {
	local host="$1"
	local user="$2"
	local direction="$3"      # up / down
	local src="$4"
	local dst="$5"
	local password="$6"
	local scp_opts=(-O -o StrictHostKeyChecking=accept-new)

	echo "ssh-keygen -R $host"
	ssh-keygen -R "$host"

	if [ "$direction" = "up" ]; then
		if [[ "$dst" == */ ]]; then
			dst="${dst}$(basename "$src")"
		fi
		if [ -n "$password" ]; then
			echo "sshpass -p '$password' scp ${scp_opts[*]} $src ${user}@${host}:$dst"
			sshpass -p "$password" scp "${scp_opts[@]}" "$src" "${user}@${host}:$dst"
		else
			echo "scp ${scp_opts[*]} $src ${user}@${host}:$dst"
			scp "${scp_opts[@]}" "$src" "${user}@${host}:$dst"
		fi

	elif [ "$direction" = "down" ]; then
		if [ -n "$password" ]; then
			echo "sshpass -p '$password' scp ${scp_opts[*]} ${user}@${host}:$src $dst"
			sshpass -p "$password" scp "${scp_opts[@]}" "${user}@${host}:$src" "$dst"
		else
			echo "scp ${scp_opts[*]} ${user}@${host}:$src $dst"
			scp "${scp_opts[@]}" "${user}@${host}:$src" "$dst"
		fi

	else
		echo "Invalid scp direction: $direction"
		echo "Use: up / down"
		return 1
	fi
}

find_usb_device_ip() {
	local usb_ip_cache_file="/tmp/ospath_usb_device_ip"
	local cached_ip=""
	local candidate_ip=""
	local ip_last=""

	usb_ip_responds_to_ping() {
		ping -q -c 1 -t 1 -W 200 "$1" >/dev/null 2>&1
	}

	usb_ip_has_ssh() {
		nc -z -n -G 1 "$1" 22 >/dev/null 2>&1
	}

	if [ -f "$usb_ip_cache_file" ]; then
		read -r cached_ip < "$usb_ip_cache_file"
		if [[ "$cached_ip" =~ ^192\.168\.1\.(19[0-9])$ ]] && usb_ip_responds_to_ping "$cached_ip" && usb_ip_has_ssh "$cached_ip"; then
			echo "$cached_ip"
			return 0
		fi
	fi

	for ip_last in 190 191 192 193 194 195 196 197 198 199; do
		candidate_ip="192.168.1.$ip_last"
		if usb_ip_responds_to_ping "$candidate_ip" && usb_ip_has_ssh "$candidate_ip"; then
			printf '%s\n' "$candidate_ip" > "$usb_ip_cache_file"
			echo "$candidate_ip"
			return 0
		fi
	done

	return 1
}

# -----------------------------
# device mapping
# -----------------------------
get_device_host() {
	case "$1" in
		aic)   echo "$ip_aicamera" ;;
		vh)    echo "$ip_visionhub" ;;
		aib)   echo "$ip_aibox" ;;
		amr)   echo "$ip_amr" ;;
		t1)    echo "$ip_testDevice1" ;;
		t2)    echo "$ip_testDevice2" ;;
		pi)    echo "raspberrypi.local" ;;
		*)     return 1 ;;
	esac
}

get_device_user() {
	case "$1" in
		pi) echo "pi" ;;
		*)  echo "root" ;;
	esac
}

get_device_password() {
	case "$1" in
		amr) echo "28006928" ;;
		*)      echo "" ;;
	esac
}

# STM32CubeIDE LiveWatch backups
# Usage: ./x.sh stm live list [TAG]
#        ./x.sh stm live save <TAG>
#        ./x.sh stm live load <TAG>
if [ "$1" = "stm" ] && [ "$2" = "live" ]; then
	case "$3" in
		list) stm_live_list "$4" ;;
		save) stm_live_save "$4" ;;
		load) stm_live_load "$4" ;;
		*)
			echo "Usage: $0 stm live {list [TAG]|save <TAG>|load <TAG>}"
			exit 1
			;;
	esac
	exit $?
fi

# ssh
if [ "$1" = "ssh" ]; then

	if [ "$2" = "dell" ]; then
		## example:
		##   ./x.sh ssh dell
		##   ./x.sh ssh dell root
		##   ./x.sh ssh dell gray.lin
		dell_user="${3:-gray.lin}"
		dell_primary="$dell_host_bonjour"
		dell_fallback="$ip_dellServer"
		dell_ssh_opts=(-o ConnectTimeout=3 -o StrictHostKeyChecking=accept-new)
		if [ -n "$3" ]; then
			echo "ssh ${dell_ssh_opts[*]} $dell_user@$dell_primary"
			if ! ssh "${dell_ssh_opts[@]}" "$dell_user@$dell_primary"; then
				echo "ssh ${dell_ssh_opts[*]} $dell_user@$dell_fallback"
				ssh "${dell_ssh_opts[@]}" "$dell_user@$dell_fallback"
			fi
		else
			echo "sshpass -p 'Zx03310331' ssh ${dell_ssh_opts[*]} $dell_user@$dell_primary"
			if ! sshpass -p 'Zx03310331' ssh "${dell_ssh_opts[@]}" "$dell_user@$dell_primary"; then
				echo "sshpass -p 'Zx03310331' ssh ${dell_ssh_opts[*]} $dell_user@$dell_fallback"
				sshpass -p 'Zx03310331' ssh "${dell_ssh_opts[@]}" "$dell_user@$dell_fallback"
			fi
			# ssh "$dell_user@$dell_primary"
		fi

	elif [ "$2" = "rev" ]; then
		# Usage: ./x.sh ssh rev <port>
		if [ -z "$3" ]; then
			echo "Usage: $0 ssh rev <port>"
			exit 1
		fi

		rev_host="bi.ethwu.com"
		rev_port="$3"
		rev_known_host="[${rev_host}]:${rev_port}"
		echo "ssh-keygen -R $rev_known_host"
		ssh-keygen -R "$rev_known_host"
		echo "ssh root@${rev_host} -p ${rev_port}"
		ssh "root@${rev_host}" -p "$rev_port"

	elif [ "$2" = "usb" ]; then
		device_ip="$(find_usb_device_ip)"

		if [ -z "$device_ip" ]; then
			echo "No USB device found in 192.168.1.190-199 (SSH port 22 unreachable)."
			exit 1
		fi

		ssh_connect "$device_ip" "root"

	else
		if host=$(get_device_host "$2" 2>/dev/null); then
			user=$(get_device_user "$2")
			password=$(get_device_password "$2")
			ssh_connect "$host" "$user" "$password"
		elif [ -n "$2" ]; then
			# fallback: direct host/ip
			ssh_connect "$2" "root"
		else
			echo "Usage:"
			echo "  $0 ssh dell [user]"
			echo "  $0 ssh rev <port>"
			echo "  $0 ssh aic"
			echo "  $0 ssh vh"
			echo "  $0 ssh aib"
			echo "  $0 ssh amr"
			echo "  $0 ssh t1"
			echo "  $0 ssh t2"
			echo "  $0 ssh pi"
			echo "  $0 ssh usb"
			echo "  $0 ssh <ip-or-host>"
			exit 1
		fi
	fi
fi

# scp
if [ "$1" = "scp" ]; then
	echo "copy files..."

	if host=$(get_device_host "$2" 2>/dev/null); then
		user=$(get_device_user "$2")

		# examples:
		#   ./x.sh scp aic up   local.txt /tmp/local.txt
		#   ./x.sh scp aic down /tmp/remote.txt .
		#   ./x.sh scp vh  down /etc/hostname .
		#
		# arg map:
		#   $3 = up/down
		#   $4 = src
		#   $5 = dst

		if [ -z "$3" ] || [ -z "$4" ] || [ -z "$5" ]; then
			echo "Usage:"
			echo "  $0 scp <device> up   <local_src>  <remote_dst>"
			echo "  $0 scp <device> down <remote_src> <local_dst>"
			echo
			echo "Devices: aic vh aib amr t1 t2 pi"
			exit 1
		fi

		scp_transfer "$host" "$user" "$3" "$4" "$5"

	elif [ "$2" = "usb" ]; then
		device_ip="$(find_usb_device_ip)"

		if [ -z "$device_ip" ]; then
			echo "No USB device found in 192.168.1.190-199 (SSH port 22 unreachable)."
			exit 1
		fi

		if [ -z "$3" ] || [ -z "$4" ] || [ -z "$5" ]; then
			echo "Usage:"
			echo "  $0 scp usb up   <local_src>  <remote_dst>"
			echo "  $0 scp usb down <remote_src> <local_dst>"
			exit 1
		fi

		scp_transfer "$device_ip" "root" "$3" "$4" "$5"

	else
		# fallback: direct host/ip
		#   ./x.sh scp 192.168.3.100 up   a.txt /tmp/a.txt
		#   ./x.sh scp myhost.local down /tmp/a.txt .
		if [ -n "$2" ] && [ -n "$3" ] && [ -n "$4" ] && [ -n "$5" ]; then
			scp_transfer "$2" "root" "$3" "$4" "$5"
		else
			echo "Usage:"
			echo "  $0 scp <device> up   <local_src>  <remote_dst>"
			echo "  $0 scp <device> down <remote_src> <local_dst>"
			echo "  $0 scp <ip-or-host> up   <local_src>  <remote_dst>"
			echo "  $0 scp <ip-or-host> down <remote_src> <local_dst>"
			exit 1
		fi
	fi
fi

if [ "$1" = "lan" ] ; then
	if [ "$2" = "scan" ] ; then
		lan="192.168.$3.0/24"
		echo "nmap -sn $lan"
		nmap -sn "$lan"
	fi
fi

# system related 
if [ "$1" = "sys" ] ; then
	if [ "$2" = "service" ] ; then
		echo "========== Service info =========="
		echo "(macOS doesn't use 'service --status-all')"
		echo "Listing loaded LaunchDaemons and LaunchAgents..."
		echo "---- System Services ----"
		launchctl list | head -n 30
		echo "---- User Services ----"
		launchctl list gui/$(id -u) | head -n 30

	elif [ "$2" = "info" ] ; then
		echo "========== System info =========="
		echo "==== macOS version ( sw_vers ) ===="
		sw_vers
		echo "==== Kernel version ( uname -a ) ===="
		uname -a
		echo "==== CPU info ( sysctl -n machdep.cpu.* ) ===="
		sysctl -n machdep.cpu.brand_string
		sysctl -n machdep.cpu.core_count
		sysctl -n machdep.cpu.thread_count
		echo "==== Memory info ( vm_stat ) ===="
		vm_stat | grep "free\|active\|inactive\|speculative"
		echo "==== Disk info ( df -h ) ===="
		df -h | grep /dev/

	elif [ "$2" = "users" ] ; then
		echo "========== Logged-in Users =========="
		who
		echo "========== All Local Users =========="
		dscl . list /Users | grep -v '^_'

	elif [ "$2" = "user" ] ; then
		echo "========== User Groups =========="
		id -Gn $3

	elif [ "$2" = "net" ] ; then
		echo "========== Network Scan =========="
		echo "nmap is not preinstalled on macOS, use 'brew install nmap' first."
		if command -v nmap >/dev/null 2>&1; then
			nmap -A 192.168.100.*
		else
			echo "nmap not found."
		fi

	else
		echo "param 3 not match"
		exit 1
	fi
fi

# vs code
if [ "$1" = "code" ] ; then
	if [ "$2" = "x" ] ; then
		code "$xDir/x.sh"
	elif [ "$2" = ".rc" ] ; then
		echo "edit ~/.zshrc"
		code ~/.zshrc
	elif [ "$2" = "fp" ] ; then
		echo "full path $3"
		code $3
	else
		echo "param 2 not match"
		exit -1
	fi
fi

# gstreamer
if [ "$1" = "gst" ] ; then

	gstVersion="1.20.3"
	# gstVersion="1.18.6"
	cerberoFolder=~/"Work/libs/cerbero"
	badSrcFolder="$cerberoFolder/build/sources/ios_universal/arm64/gst-plugins-bad-1.0-$gstVersion"
	
	configfile="cross-ios-universal.cbc"
	# configfile="cross-ios-arm64.cbc"

	echo "cerberoFolder:$cerberoFolder"
	echo "badSrcFolder:$badSrcFolder"

	if [ "$2" = "c" ] ; then
		echo "clean GStreamer installed folders"
		sudo rm -rf ~/Library/Developer/Xcode/Templates
		sudo rm -rf ~/Library/Developer/GStreamer
	elif [ "$2" = "chmod" ] ; then
		echo "make source files r/w"
		cd $badSrcFolder
		sudo chmod -R 777 .

	elif [ "$2" = "e" ] ; then
		cd $cerberoFolder
		code cerbero/build/recipe.py
		code build/sources/ios_universal/arm64/gstreamer-1.0/subprojects/gst-plugins-bad/sys/applemedia/avfvideosrc.h
		code build/sources/ios_universal/arm64/gstreamer-1.0/subprojects/gst-plugins-bad/sys/applemedia/avfvideosrc.m

	elif [ "$2" = "udp" ] ; then
		echo "GStreamer start udp stream server"
		gst-launch-1.0 -v udpsrc port=5000 caps="application/x-rtp,media=video,encoding-name=H264" ! rtph264depay ! avdec_h264 ! videoconvert ! autovideosink

	elif [ "$2" = "b" ] ; then
		echo "build GStreamer..."
		cd $cerberoFolder

		if [ "$3" = "env" ] ; then
			echo "bootstrap, setup environment"
			sudo ./cerbero-uninstalled -c config/$configfile bootstrap
		
		elif [ "$3" = "bad" ] ; then
			echo "build gst-plugins-bad..."
			sudo ./cerbero-uninstalled -c config/$configfile buildone gst-plugins-bad-1.0
		 
		elif [ "$3" = "all" ] ; then
			echo "package GStreamer..."
			ls
			rm -f "gstreamer-1.0-devel-$gstVersion-ios-universal.pkg"
			rm -f "ios-framework-$gstVersion-universal.pkg"
			ls
			sudo ./cerbero-uninstalled -c config/$configfile package gstreamer-1.0 
			open $cerberoFolder
		
		elif [ "$3" = "c" ] ; then
			echo "wipe GStreamer installed folders"
			sudo ./cerbero-uninstalled -c config/$configfile wipe
			sudo rm -rf $cerberoFolder/build
		else
			echo "param 3 not match"
		fi
	
	else
		echo "param 2 not match"
	fi
fi

# open finder
if [ "$1" = "f" ] ; then
	if [ "$2" = "code" ] ; then
		# vs code snippet folders
		open ~/"Library/Application Support/Code/User/snippets"

	else
		open .
	fi
fi

# cd folders && open explorer
if [ "$1" = "cd" ] ; then

	if [ "$2" = "vscode" ] ; then
		# vs code snippet folders
		open ~/"Library/Application Support/Code/User/snippets"

	elif [ "$2" = "gst" ] ; then
		open ~/"Work/libs/cerbero"
	fi
	
	if [ "$2" = "." ] ; then
		open .
	fi	
		
fi

# related
if [ "$1" = "clean" ] ; then

	#  clean pod
	if [ "$2" = "pod" ] ; then
		echo "pod clean, should in project dir"
		# sudo gem install cocoapods-clean
		# rm -rf ~/Library/Caches/CocoaPods
		# rm -rf ~/Library/Developer/Xcode/DerivedData/*
		# rm -rf Pods
		pod deintegrate
		rm -f Podfile.lock

	elif [ "$2" = "ds" ] ; then
		echo "clean *.DS_Store"
		find . -name "*.DS_Store" -exec rm -f {} \; 

	else
		echo "============================================"
		echo "pod >> pod clean, should in project dir"
		echo "ds >> clean *.DS_Store"
		echo "============================================"
	fi

fi

# kill
if [ "$1" = "kill" ] ; then
	sudo ps aux | grep TextInputMenuAgent | awk '{print $2}' | xargs kill -9
	sudo ps aux | grep distnoted | awk '{print $2}' | xargs kill -9
fi

# patch
if [ "$1" = "patch" ] ; then

	if [ "$2" = "gen" ] ; then
		# generate a patch file
		if [ ! -n "$3" ] || [ ! -n "$4" ] || [ ! -n "$5" ] ; then
			echo "param 3 & 4 & 5 shoud not be null"
			echo "diff -uN \"oldFile\" \"newFile\" > patch"
			exit -1
		fi
		
		diff -uN $3 $4 > $5.patch

	elif [ "$2" = "p" ] ; then
		# patch
		if [ ! -n "$3" ] || [ ! -n "$4" ] ; then
			echo "param 3 & 4 shoud not be null"
			exit -1
		fi

		patch $3 < $4

	elif [ "$2" = "r" ] ; then
		# restore 
		if [ ! -n "$3" ] || [ ! -n "$4" ] ; then
			echo "param 3 & 4 shoud not be null"
			exit -1
		fi

		patch -RE $3 < $4

	else
		echo "generate a patch file"
		echo "diff -uN originFile newFile > patchFile"
		
	fi 

fi

# rename project
if [ "$1" = "rename" ] ; then

	if [ ! -n "$2" ] || [ ! -n "$3" ] ; then
		echo "param 3 & 4 shoud not be null"
		exit -1
	fi

	if [ "$4" = "1" ] ; then
		echo "step 1 : rename file content"
		find . -name "*.*" -type f -exec sed -i "" "s/$2/$3/g" {} \; 
	elif [ "$4" = "2" ] ; then
		echo "step 2 : rename file name"
		find . -name "*$2*" -type f -exec rename "s/$2/$3/g" {} \; 	
	elif [ "$4" = "3" ] ; then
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
fi

# react native related
if [ "$1" = "rn" ] ; then
	
	PackectManagementTool=yarn
	
	# init project
	# PmxHome >> 0.60.5 
	if [ "$2" = "init" ] ; then
		if [ -n "$3" ] ; then
			if [ -z "$4" ] ; then
				npx react-native init $3			
			else
				npx react-native init --version $4 $3
			fi	
		else
			echo "please input project name"
		fi
	fi

	# react-native version
	if [ "$2" = "v" ] ; then
		react-native -v
	fi

	# run project
	if [ "$2" = "x" ] ; then

		if [ -z "$3" ] ; then
			echo "default run iOS"
			npx react-native run-ios
		else
			echo "run android"
			npx react-native run-android
		fi
	fi

	# run metro bunduler
	if [ "$2" = "xnode" ] ; then

		if [ "$3" = "c" ] ; then
			watchman watch-del-all
			npm start -- --reset-cache		
		else
			npm start
		fi
	fi

	# add a react-native module
	if [ "$2" = "module+" ] ; then
		echo "add a react-native module"
		if [ -n "$3" ] ; then
			npm install --save $3
		else
			echo "please input moudle"
		fi
	fi
	if [ "$2" = "module++" ] ; then
		echo "add a react-native module [with link]"
		if [ -n "$3" ] ; then
			npm install --save $3
			react-native link $3
		else
			echo "please input moudle"
		fi
	fi

	# remove a react-native module
	if [ "$2" = "module-" ] ; then
		echo "remove a react-native module"
		if [ -n "$3" ] ; then
			# react-native unlink $3
			npm uninstall --save $3
		else
			echo "please input moudle"
		fi
	fi
	if [ "$2" = "module--" ] ; then
		echo "remove a react-native module [with link]"
		if [ -n "$3" ] ; then
			react-native unlink $3
			npm uninstall --save $3
		else
			echo "please input moudle"
		fi
	fi

	if [ "$2" = "clean" ] ; then
		echo "clean a react-native project"
		cd ios
		xcodebuild clean 

		cd ..
		cd android
		./gradlew clean
	fi

	# change react-native version
	if [ "$2" = "cv" ] ; then
		if [ -n "$3" ] ; then
			npm install react-native@$3
		else
			echo "please input version, ex:0.63.0"
		fi
	fi
	# upgrade react-native version
	if [ "$2" = "uv" ] ; then
		if [ -n "$3" ] ; then
			npx react-native upgrade $3
		else
			npx react-native upgrade		
		fi
	fi

fi

# docker
if [ "$1" = "dk" ] ; then

	if [ "$2" = "i" ] ; then
		# image related
		if  [ "$3" = "ins" ] ; then
			#inspect valume
			echo "========== docker volume inspect 'Volume Name' ========== " 
			docker volume inspect $4
		elif  [ "$3" = "rm" ] ; then
			echo "========== docker image rm $4 ========== " 
			docker image rm $4
		else
			# list images
			echo "========== docker image ls ========== " 
			docker image ls
		fi

	elif [ "$2" = "c" ] ; then
		# container related
		if  [ "$3" = "ins" ] ; then
			echo "========== docker inspect 'container id'========== " 
			docker inspect $4
		elif  [ "$3" = "stop" ] ; then
			echo "========== docker container stop 'Container ID' ========== " 
			docker container stop $4
		elif  [ "$3" = "rm" ] ; then
			echo "========== docker container rm 'Container ID' ========== " 
			docker container rm $4
		else
			# list containers
			echo "========== docker container ls ========== " 
			docker container ls
		fi
		
	elif [ "$2" = "v" ] ; then

		if  [ "$3" = "ins" ] ; then
			#inspect valume
			echo "========== docker volume inspect 'Volume Name' ========== " 
			docker volume inspect $4
		elif  [ "$3" = "rm" ] ; then
			# inspect valume
			echo "========== docker volume rm 'Volume Name' ========== " 
			docker volume rm -f $4
		else
			echo "========== docker volume ls ========== " 
			docker volume ls
		fi

	elif [ "$2" = "bash" ] ; then

		if [ -n "$3" ] ; then
			echo "========== docker exec -it $3 bash ========== " 
			docker exec -it $3 bash
		else
			echo ">> container ID needed!"
			echo "========== docker container ls ========== " 
			docker container ls
		fi

	elif [ "$2" = "clean" ] ; then

		if [ "$3" = "all" ] ; then
			# remove all stopped containers, all dangling images, all unused volumes, and all unused networks
			echo "========== docker system prune --volumes ========== " 
			# docker system prune
			docker system prune --volumes

		elif  [ "$3" = "i" ] ; then
			# remove image
			if [ -n "$4" ] ; then
				echo "========== docker image rm $4 ========== " 
				docker image rm $4

				# >> To remove all images which are not referenced by any existing container
				# docker image prune -a 
			else
				echo "========== docker image ls ========== " 
				docker image ls
			fi
		else
			echo "Param 3 not match" 
		fi
	else
		echo "param 2 not match"
		exit -1
	fi
fi

# docker-compose
if [ "$1" = "dkc" ] ; then
	if [ -n "$3" ] ; then
		if [ "$2" = "up" ] ; then
			echo "========== docker-compose -f $3 up ========== " 
			# docker-compose -f $3 up -d
			docker-compose -f $3 up
		elif [ "$2" = "down" ] ; then
			echo "========== docker-compose -f $3 up ========== " 
			docker-compose -f $3 down
		elif [ "$2" = "r" ] ; then
			echo "========== docker-compose -f $3 up ========== " 
			docker-compose -f $3 down
			docker-compose -f $3 up -d
		else
			echo "========== docker-compose donothing ========== " 
		fi
	else
		if [ "$2" = "up" ] ; then
			echo "========== docker-compose  ========== " 
			docker-compose up -d
		elif [ "$2" = "down" ] ; then
			docker-compose down
		elif [ "$2" = "r" ] ; then
			docker-compose down
			docker-compose up -d
		else
			echo "========== docker-compose donothing ========== " 
		fi
	fi
fi

# find content
if [ "$1" = "grep" ] ; then

	grep -r $2 .

fi

# dmesg
if [ "$1" = "dmesg" ] ; then

	adb shell cat /proc/kmsg | grep -v 'restore'

fi

# updata file's date tag
if [ "$1" = "uf" ] ; then

	if [ "$2" = "wpas" ] ; then

		cd $prjRoot/$prjDir/android/external/wpa_supplicant_8
		find . -name "*" -exec touch {} \;

	fi
	
	if [ "$2" = "dhd" ] ; then

		cd $prjRoot/$prjDir/kernel/drivers/net/wireless/bcmdhd
		find . -name "*" -exec touch {} \;
	fi

	if [ "$2" = "wl" ] ; then

		cd $prjRoot/$prjDir/android/hardware/libhardware_legacy/wifi
		find . -name "*" -exec touch {} \;
	fi	
	
	if [ "$2" = "jni" ] ; then

		cd $prjRoot/$prjDir/android/frameworks/base/core/jni
		find . -name "android_net_wifi_Wifi.cpp" -exec touch {} \;
	fi	

	if [ "$2" = "fwb_wifi" ] ; then

		cd $prjRoot/$prjDir/android/frameworks/base/wifi/java/android/net
		find . -name "*" -exec touch {} \;
	fi		

	if [ "$2" = "wpasl" ] ; then

		cd $prjRoot/$prjDir/android/hardware/broadcom/wlan/bcmdhd/wpa_supplicant_8_lib
		find . -name "*" -exec touch {} \;
	fi	
		
	if [ "$2" = "wt" ] ; then

		cd $prjRoot/$prjDir/android/system/extras/tests/wifi
		find . -name "*" -exec touch {} \;
	fi	
	
	if [ "$2" = "." ] ; then

		find . -name "*" -exec touch {} \;
	fi

fi


# chmod -R 777
if [ "$1" = "chmod" ] ; then

	if [ "$2" = "wpas" ] ; then

		cd $prjRoot/$prjDir/android/external/
		chmod -R 777 wpa*

	fi
	
	if [ "$2" = "dhd" ] ; then

		cd $prjRoot/$prjDir/kernel/drivers/net/wireless
		chmod -R 777 bcmdhd
	fi

	if [ "$2" = "wl" ] ; then

		cd $prjRoot/$prjDir/android/hardware/libhardware_legacy/wifi
		chmod -R 777 .
	fi	

	if [ "$2" = "fw_wifi" ] ; then

		cd $prjRoot/$prjDir/android/frameworks/base/wifi
		chmod -R 777 .
	fi		

	if [ "$2" = "fw_srv" ] ; then

		cd $prjRoot/$prjDir/android/frameworks/base/services
		chmod -R 777 .
	fi	
	
	if [ "$2" = "wpasl" ] ; then

		cd $prjRoot/$prjDir/android/hardware/broadcom/wlan/bcmdhd/wpa_supplicant_8_lib
		chmod -R 777 .
	fi
	
	if [ "$2" = "wt" ] ; then

		cd $prjRoot/$prjDir/android/system/extras/tests/wifi
		chmod -R 777 .
	fi	

	if [ "$2" = "." ] ; then
	
		chmod -R 777 .
	fi		
fi

# PJSIP
if [ "$1" = "pj" ] ; then
	echo "pjsip...."
	cd /Users/graylin/Work/Prj_RN/lib/source/Vialer-pjsip-iOS-master
	if [ "$2" = "b" ] ; then
		echo "build...."
		./vialerbuild --no-download-pjsip-src --no-clean-pjsip-src --no-bitcode
		# ./vialerbuild --no-download-pjsip-src --no-bitcode
		# ./vialerbuild --no-bitcode

		echo "build....done"		
	fi
	
fi

# zip
if [ "$1" = "zip" ] ; then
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
        echo ">>>> bz2 $2 to $out.tar.bz2"
        echo "tar -jcvf $out.tar.bz2 \"$2\""
        tar -jcvf "$out.tar.bz2" "$2"

    # === zip ===
    elif [ "$type" = "zip" ]; then
        echo ">>>> zip $2 to $out.zip"
        echo "zip -r $out.zip \"$2\""
        zip -r "$out.zip" "$2"

    # === default: gzip ===
    else
        echo ">>>> gzip $2 to $out.tar.gz"
        echo "tar -zcvf $out.tar.gz \"$2\""
        tar -zcvf "$out.tar.gz" "$2"
    fi
fi
if [ "$1" = "unzip" ] ; then
    echo ">>>> unzip file: $2"

    if [[ "$2" == *.tar.gz || "$2" == *.tgz ]]; then
		echo "tar -zxvf "$2""
        tar -zxvf "$2"
    elif [[ "$2" == *.tar.bz2 || "$2" == *.tbz || "$2" == *.tbz2 ]]; then
		echo "tar -jxvf "$2""
        tar -jxvf "$2"
    else
        echo "Unsupported file format: $2"
    fi
fi

if [ "$1" = "ping" ] ; then
	if [ "$2" = "aic" ] ; then
		echo "ping $ip_aicamera ..."
		ping $ip_aicamera
	fi
fi

# Format one macOS disk partition (diskutil mounts the new volume automatically).
if [ "$1" = "df" ]; then
	fs_type="$2"
	partition="$3"

	if [ "$#" -ne 3 ] || [[ ! "$partition" =~ ^/dev/disk[0-9]+s[0-9]+$ ]]; then
		echo "Usage: $0 df <fat32|vfat|exfat> <partition>" >&2
		echo "  partition: required, e.g. /dev/disk4s1 (check with: diskutil list)" >&2
		echo "Example: $0 df fat32 /dev/disk4s1" >&2
		echo "Available disks and partitions:"
		diskutil list
		exit 1
	fi

	case "$fs_type" in
		fat32|vfat) disk_format="FAT32" ;;
		exfat)      disk_format="ExFAT" ;;
		*)
			echo "Usage: $0 df <fat32|vfat|exfat> <partition>" >&2
			echo "ext4 is not supported by macOS diskutil." >&2
			exit 1
			;;
	esac

	if ! diskutil info "$partition" >/dev/null; then
		echo "Partition not found: $partition" >&2
		exit 1
	fi

	echo "Formatting $partition as $disk_format (USBDISK)..."
	diskutil eraseVolume "$disk_format" USBDISK "$partition" || exit 1
fi

# edit x
if [ "$1" = "ex" ] ; then
	echo "edit x...."
	cd $prjRoot/myPath
	gedit x
	echo "edit x....done"
fi

if [ "$1" = "size" ] ; then
    
    # must have a target path
    if [ -z "$2" ]; then
        echo "❗ No target specified!"
        echo "Usage: $0 size <path> [d|m <depth>]"
        exit 1
    fi
    
    # === List directory size (one level) ===
    if [ "$3" = "d" ]; then
        echo "sudo du -h -d 1 \"$2\" | sort -h"
        sudo du -h -d 1 "$2" | sort -h
        exit 0
    fi
    
    # === Max depth mode (m) ===
    if [ "$3" = "m" ] && [ -n "$4" ] && [[ "$4" =~ ^[0-9]+$ ]]; then
        echo "sudo du -h -d $4 \"$2\" | sort -h"
        sudo du -h -d "$4" "$2" | sort -h
        exit 0
    fi
    
    # === Default: summary only (file or folder size) ===
    echo "sudo du -sh \"$2\""
    sudo du -sh "$2"
fi

if [ "$1" = "c" ] ; then
	echo "clear terminal..."
	clear
fi

mac_cleansys() {
  local mode="${1:-check}"
  local app_keyword="${2:-}"
  local app_depth="${3:-1}"
  local cleaned_any=0

  _report_mac_space() {
    echo
    echo "[1/8] Disk usage"
    df -h /

    echo
    echo "[2/8] Top-level ~/Library usage"
    du -hxd1 ~/Library 2>/dev/null | sort -hr | head -20

    echo
    echo "[3/8] Cache usage"
    du -sh ~/Library/Caches 2>/dev/null
    sudo du -sh /Library/Caches 2>/dev/null

    echo
    echo "[4/8] Logs usage"
    du -sh ~/Library/Logs 2>/dev/null
    sudo du -sh /private/var/log 2>/dev/null

    echo
    echo "[5/8] Xcode / Simulator usage"
    du -sh ~/Library/Developer 2>/dev/null
    sudo du -sh /Library/Developer/CoreSimulator 2>/dev/null

    echo
    echo "[6/8] Docker Desktop usage"
    du -sh ~/Library/Containers/com.docker.docker 2>/dev/null
    du -sh ~/Library/Containers/com.docker.docker/Data/vms 2>/dev/null

    echo
    echo "[7/8] /private/var usage"
    sudo du -hxd1 /private/var 2>/dev/null | sort -hr | head -20

    echo
    echo "[8/8] Time Machine snapshots"
    tmutil listlocalsnapshots / 2>/dev/null || true
  }

  _safe_empty_dir() {
    local target="$1"

    if [ -d "$target" ]; then
      find "$target" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true
      cleaned_any=1
    fi
  }

  _docker_cleanup() {
    if ! command -v docker >/dev/null 2>&1; then
      echo "  docker not available, skip."
      return
    fi

    echo "- Docker builder prune"
    docker builder prune -f >/dev/null 2>&1 || true

    echo "- Docker image/container/network prune"
    docker system prune -f >/dev/null 2>&1 || true

    cleaned_any=1
  }

  _report_app_storage() {
    echo
    echo "[App 1/3] ~/Library/Application Support"
    du -hxd1 ~/Library/Application\ Support 2>/dev/null | sort -hr | head -30

    echo
    echo "[App 2/3] ~/Library/Group Containers"
    echo "  note: Group Containers are often counted by macOS as System Data"
    du -hxd1 ~/Library/Group\ Containers 2>/dev/null | sort -hr | head -30

    echo
    echo "[App 3/3] ~/Library/Containers"
    du -hxd1 ~/Library/Containers 2>/dev/null | sort -hr | head -30
  }

  _print_storage_hints() {
    local path="$1"

    case "$path" in
      *"/Caches"|*"/Caches/"*|*"/tmp"|*"/tmp/"*)
        echo "  hint: likely cache/tmp, usually safe after quitting the app"
        ;;
      *"/Group Containers/"*)
        echo "  hint: Group Container data is often counted as System Data"
        echo "  hint: may contain real user data, inspect before deleting"
        ;;
      *"/Containers/"*)
        echo "  hint: sandbox container, may include caches plus app data"
        ;;
      *"/Application Support/"*)
        echo "  hint: Application Support often ends up in System Data"
        echo "  hint: may contain settings, databases, downloads, or caches"
        ;;
    esac
  }

  _print_match_report() {
    local match_path="$1"
    local depth="$2"

    du -sh "$match_path" 2>/dev/null
    _print_storage_hints "$match_path"
    du -hxd"$depth" "$match_path" 2>/dev/null | sort -hr | head -30

    if [ -d "$match_path/Real/Library/Data/Caches" ]; then
      echo "  cache hot spot: $match_path/Real/Library/Data/Caches"
    fi

    if [ -d "$match_path/Data/Caches" ]; then
      echo "  cache hot spot: $match_path/Data/Caches"
    fi

    echo
  }

  _print_remove_candidates() {
    local keyword="$1"
    local found_any=0
    local match_path
    local tmp_matches
    local app_support_dir="${HOME}/Library/Application Support"
    local group_containers_dir="${HOME}/Library/Group Containers"
    local containers_dir="${HOME}/Library/Containers"

    if [ -z "$keyword" ]; then
      echo "Usage: mac_cleansys rmapp <keyword>"
      return 1
    fi

    tmp_matches="/tmp/mac_cleansys_rmapp_$$.txt"
    : > "$tmp_matches"

    echo
    echo "Dry run only. Review targets before deleting anything."
    echo "Suggested order: quit app -> move to Trash or rm manually -> reinstall"

    echo
    echo "[Remove candidates 1/3] ~/Library/Application Support"
    find "$app_support_dir" -mindepth 1 -maxdepth 1 -iname "*$keyword*" -print 2>/dev/null > "$tmp_matches"
    while IFS= read -r match_path; do
      found_any=1
      du -sh "$match_path" 2>/dev/null
      _print_storage_hints "$match_path"
      echo "  rm -rf \"$match_path\""
      echo
    done < "$tmp_matches"

    echo
    echo "[Remove candidates 2/3] ~/Library/Group Containers"
    find "$group_containers_dir" -mindepth 1 -maxdepth 1 -iname "*$keyword*" -print 2>/dev/null > "$tmp_matches"
    while IFS= read -r match_path; do
      found_any=1
      du -sh "$match_path" 2>/dev/null
      _print_storage_hints "$match_path"
      echo "  rm -rf \"$match_path\""
      echo
    done < "$tmp_matches"

    echo
    echo "[Remove candidates 3/3] ~/Library/Containers"
    find "$containers_dir" -mindepth 1 -maxdepth 1 -iname "*$keyword*" -print 2>/dev/null > "$tmp_matches"
    while IFS= read -r match_path; do
      found_any=1
      du -sh "$match_path" 2>/dev/null
      _print_storage_hints "$match_path"
      echo "  rm -rf \"$match_path\""
      echo
    done < "$tmp_matches"

    /bin/rm -f "$tmp_matches"

    if [ "$found_any" = "0" ]; then
      echo
      echo "No matching app-owned storage found for keyword: $keyword"
    fi
  }

  _inspect_app_keyword() {
    local keyword="$1"
    local depth="${2:-1}"

    if [ -z "$keyword" ]; then
      _report_app_storage
      return
    fi

    echo
    echo "Inspecting app storage for keyword: $keyword (depth=$depth)"

    echo
    echo "[Match 1/3] ~/Library/Application Support"
    find ~/Library/Application\ Support -mindepth 1 -maxdepth 1 -iname "*$keyword*" -print 2>/dev/null | while IFS= read -r match_path; do
      _print_match_report "$match_path" "$depth"
    done

    echo
    echo "[Match 2/3] ~/Library/Group Containers"
    find ~/Library/Group\ Containers -mindepth 1 -maxdepth 1 -iname "*$keyword*" -print 2>/dev/null | while IFS= read -r match_path; do
      _print_match_report "$match_path" "$depth"
    done

    echo
    echo "[Match 3/3] ~/Library/Containers"
    find ~/Library/Containers -mindepth 1 -maxdepth 1 -iname "*$keyword*" -print 2>/dev/null | while IFS= read -r match_path; do
      _print_match_report "$match_path" "$depth"
    done
  }

  if [ "$mode" = "app" ] || [ "$mode" = "app2" ] || [ "$mode" = "app3" ] || [ "$mode" = "rmapp" ]; then
    :
  else
    echo "========== mac_cleansys: $mode =========="
    _report_mac_space
  fi

  case "$mode" in
    check)
      echo
      echo "Check only. No files deleted."
      ;;

    clean)
      echo
      echo "Cleaning safe items..."

      echo "- Clean user caches"
      _safe_empty_dir ~/Library/Caches

      echo "- Clean user logs"
      _safe_empty_dir ~/Library/Logs

      echo "- Clean old simulator runtimes (unavailable only)"
      if xcrun simctl list >/dev/null 2>&1; then
        xcrun simctl delete unavailable || true
      else
        echo "  simctl not available, skip."
      fi

      echo "- Thin local snapshots"
      sudo tmutil thinlocalsnapshots / 10000000000 4 2>/dev/null || true

      echo
      echo "After clean:"
      _report_mac_space
      ;;

    deep)
      echo
      echo "Deep cleaning common dev junk..."

      echo "- Clean user caches"
      _safe_empty_dir ~/Library/Caches

      echo "- Clean user logs"
      _safe_empty_dir ~/Library/Logs

      echo "- Clean Xcode DerivedData"
      _safe_empty_dir ~/Library/Developer/Xcode/DerivedData

      echo "- Clean Xcode Archives"
      _safe_empty_dir ~/Library/Developer/Xcode/Archives

      echo "- Clean unavailable simulator devices"
      if xcrun simctl list >/dev/null 2>&1; then
        xcrun simctl delete unavailable || true
      else
        echo "  simctl not available, skip."
      fi

      echo "- Thin local snapshots"
      sudo tmutil thinlocalsnapshots / 20000000000 4 2>/dev/null || true

      echo
      echo "After deep clean:"
      _report_mac_space
      ;;

    docker)
      echo
      echo "Cleaning Docker build/cache data..."
      _docker_cleanup

      echo
      echo "After docker clean:"
      _report_mac_space
      ;;

    app)
      echo
      if [ -n "$app_keyword" ]; then
        echo "Inspecting app-owned storage for: $app_keyword"
        _inspect_app_keyword "$app_keyword" "$app_depth"
      else
        echo "Inspecting app-owned storage..."
        _report_app_storage
      fi
      ;;

    app2)
      echo
      if [ -n "$app_keyword" ]; then
        echo "Inspecting app-owned storage for: $app_keyword (deeper view)"
        _inspect_app_keyword "$app_keyword" 2
      else
        echo "Usage: mac_cleansys app2 <keyword>"
        return 1
      fi
      ;;

    app3)
      echo
      if [ -n "$app_keyword" ]; then
        echo "Inspecting app-owned storage for: $app_keyword (depth 3 view)"
        _inspect_app_keyword "$app_keyword" 3
      else
        echo "Usage: mac_cleansys app3 <keyword>"
        return 1
      fi
      ;;

    rmapp)
      echo
      if [ -n "$app_keyword" ]; then
        echo "Printing remove candidates for app-owned storage: $app_keyword"
        _print_remove_candidates "$app_keyword"
      else
        echo "Usage: mac_cleansys rmapp <keyword>"
        return 1
      fi
      ;;

    *)
      echo "Usage: mac_cleansys [check|clean|deep|docker|app [keyword] [depth]|app2 <keyword>|app3 <keyword>|rmapp <keyword>]"
      return 1
      ;;
  esac
}

if [ "$1" = "cleansys" ]; then
    mac_cleansys "${2:-check}" "${3:-}"
fi

# git
if [ "$1" = "git" ]; then
    if [ "$2" = "l" ]; then
        echo "git log --oneline"
        git log --oneline
    elif [ "$2" = "f" ]; then
        echo "git show --first-parent --format= --name-only --end-of-options ${3:-HEAD}^{commit} --"
        git show --first-parent --format= --name-only --end-of-options "${3:-HEAD}^{commit}" --
    elif [ "$2" = "c" ]; then
        echo "git commit -a -m \"$3\""
        git commit -a -m "$3"
    elif [ "$2" = "p" ]; then
        echo "git format-patch \"$3\"..\"$4\""
        git format-patch "$3".."$4"
    elif [ "$2" = "sf" ]; then
        echo "git stash push -- \"$3\""
        git stash push -- "$3"
    else
        echo "git status"
        git status
    fi
fi

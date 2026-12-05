#!/bin/bash
# Multi-platform build system
# Copyright (C) 2016-2026 Davide Madrisan <d.madrisan@proton.me>

PROGNAME="${0##*/}"
PROGPATH="${0%/*}"
REVISION=3

die () { echo -e "$PROGNAME: error: $1" 1>&2; exit 1; }
msg () { echo "*** info: $1"; }
msg_debug () { echo "*** debug: $1"; }

# run a command (or a sequence of commands) inside the build container
container_exec () { podman exec -i "$container" /bin/sh -c "$1"; }

usage () {
   cat <<__EOF
Usage: $PROGNAME -o <os> -s <shared> [-d <distro>] [--spec <file>] \
[-t <folder>] -v <version>
       $PROGNAME --help
       $PROGNAME --version

Where:
   -d|--distro : distribution name (default: no distribution set)
   -o|--os     : distribution (example: fedora:45)
   -s|--shared : shared folder that will be mounted in the container
      --spec   : the specfile to be used for building the rpm packages
   -t|--target : the directory where to copy the rpm packages
   -v|--pckver : the package version
   -g|--gid    : group ID of the user 'developer' used for building the software
                 (default: your group ID)
   -u|--uid    : user ID of the user 'developer' used for building the software
                 (default: your user ID)

Supported distributions:
   Alpine Linux, CentOS Stream, Debian, Fedora, Rocky Linux
   (the versions packages are built for are the TARGETS_* lists
    in packages/Makefile.am)

Examples (from the packages folder, as "make -C packages <target>" does):
       $0 -s ..:/shared:rw \\
          --spec specs/nagios-plugins-linux.spec \\
          -t pcks/fedora-45 -g \$(id -g) -u \$(id -u) -v 35 -o fedora:45
       $0 -s ..:/shared:rw \\
          -t pcks/debian-trixie -g \$(id -g) -u \$(id -u) -v 35 -o debian:trixie-slim

__EOF
}

help () {
   cat <<__EOF
$PROGNAME v$REVISION - containerized software build checker
Copyright (C) 2016-2026 Davide Madrisan <d.madrisan@proton.me>

__EOF

   usage
}

while test -n "$1"; do
   case "$1" in
      --help|-h) help; exit 0 ;;
      --version|-V)
         echo "$PROGNAME v$REVISION"
         exit 0 ;;
      --distro|-d)
         usr_distro="$2"; shift ;;
      --gid|-g)
         usr_gid="$2"; shift ;;
      --os|-o)
         usr_os="$2"; shift ;;
      --shared|-s)
         usr_disk="$2"; shift ;;
      --spec)
         usr_specfile="$2"; shift ;;
      --target|-t)
         usr_targetdir="$2"; shift ;;
      --pckver|-v)
         usr_pckver="$2"; shift ;;
      --uid|-u)
         usr_uid="$2"; shift ;;
      --*|-*) die "unknown argument: $1" ;;
      *) die "unknown option: $1" ;;
    esac
    shift
done

[ "$usr_disk" ] || { usage; exit 1; }
[ "$usr_os" ] || { usage; exit 1; }
[ "$usr_specfile" ] &&
 { [ -r "$usr_specfile" ] || die "no such file: $usr_specfile"; }
[ "$usr_pckver" ] || { usage; exit 1; }
: "${usr_gid:=$(id -g)}"
: "${usr_uid:=$(id -u)}"

# parse the shared disk string
IFS_save="$IFS"
IFS=":"; set -- $usr_disk
shared_disk_host="$(readlink -f "$1")"
shared_disk_container="$2"
shared_disk_mode="$3"   # optional, e.g. rw or ro
IFS="$IFS_save"

([ "$shared_disk_host" ] && [ "$shared_disk_container" ]) ||
   die "bad syntax for --shared"

msg_debug "shared_disk_host is $shared_disk_host"
msg_debug "shared_disk_container is $shared_disk_container"

if [ "$usr_specfile" ]; then
   specfile="$(readlink -f "$usr_specfile")"
   case "$specfile" in
      ${shared_disk_host}*)
          specfile="./${specfile#$shared_disk_host}" ;;
      *) die "the specfile must be in $shared_disk_host" ;;
   esac
fi
if [ "$usr_targetdir" ]; then
   targetdir="$(readlink -m "$usr_targetdir")"
   case "$targetdir" in
      ${shared_disk_host}*)
         targetdir="$shared_disk_container/${targetdir#$shared_disk_host}" ;;
      *) die "the target dir must be in $shared_disk_host" ;;
   esac
fi

# a unique container name, e.g. fedora_45_Xq3_kd8Z (without the registry,
# e.g. docker.io/library/fedora:45)
container="${usr_os##*/}"
container="${container//:/_}_$(tr -dc _A-Za-z0-9 </dev/urandom | head -c8)"

msg "instantiating the container $container based on $usr_os ..."
# "run -d" also starts the container: -t keeps its shell waiting for commands.
# The container is rootless (no sudo is needed): root in the container is
# your user on the host.  keep-id maps your user to the uid and gid of the
# user 'developer' instead, so the packages it copies to the shared folder
# belong to you; "--user root" keeps root as the user running the commands.
# On SELinux hosts (e.g. Fedora) the container cannot read the shared folder
# unless it is relabelled (":z") or labelling is disabled for this container:
# do the latter, to leave the labels of the source tree untouched.
podman run -itd --name "$container" \
   --userns="keep-id:uid=$usr_uid,gid=$usr_gid" --user root \
   --security-opt label=disable \
   -v "$shared_disk_host:$shared_disk_container${shared_disk_mode:+:$shared_disk_mode}" \
   "$usr_os" /bin/sh >/dev/null ||
   die "failed to create a new container with os $usr_os"

# remove the container whenever the script exits, including when a later
# step dies or the user interrupts the build
cleanup () {
   msg "removing the temporary container ..."
   podman rm -f "$container" >/dev/null
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# read the address from the network(s) the container is attached to:
# rootless containers usually have no address of their own
ipaddr="$(podman inspect \
   --format '{{ range .NetworkSettings.Networks }}{{ .IPAddress }} {{ end }}' \
   "$container")"
ipaddr="${ipaddr% }"
ipaddr="${ipaddr:-none}"

# all the supported distributions provide /etc/os-release, for instance:
# "alpine 3.25.0", "centos 9", "debian 13", "fedora 45", "rocky 10.0"
os_release="$(container_exec '. /etc/os-release && echo "$ID $VERSION_ID"')" ||
   die "cannot read /etc/os-release in $container"
read -r os_id os_version <<< "$os_release"
os="$os_id-$os_version"

case "$os_id" in
   alpine)
      pck_format="apk"
      pck_install="apk add"
      pcks_dev="alpine-sdk autoconf automake bzip2 curl-dev libtool linux-headers m4 xz"
      have_libcurl="1"
      have_libvarlink="0"
   ;;
   centos)
      pck_format="rpm"
      pck_install="yum install -y"
      pck_dist=".el${os_version%%.*}"
      pcks_dev="bzip2 make gcc libcurl-devel rpm-build util-linux xz"
      have_libcurl="1"
      have_libvarlink="0"
   ;;
   debian)
      pck_format="deb"
      pck_install="\
export DEBIAN_FRONTEND=noninteractive;
apt-get update && apt-get -y --no-install-recommends install"
      pcks_dev="\
build-essential bzip2 debhelper devscripts fakeroot gcc make pkg-config xz-utils"
      pcks_dev="$pcks_dev libcurl4-gnutls-dev" ;;
   fedora)
      pck_format="rpm"
      pck_install="dnf install -y"
      pck_dist=".fc${os_version}"
      pcks_dev="bzip2 make gcc libcurl-devel libvarlink-devel xz rpm-build util-linux"
      have_libcurl="1"
      have_libvarlink="1" ;;
   rocky)
      pck_format="rpm"
      pck_install="dnf install -y"
      # keep the major version only (10.0 -> el10)
      pck_dist=".el${os_version%%.*}"
      pcks_dev="bzip2 make gcc libcurl-devel xz rpm-build util-linux"
      have_libcurl="1"
      have_libvarlink="0" ;;
   *) die "unsupported os: $os" ;;
esac
pck_dist="${pck_dist}${usr_distro:+.$usr_distro}"

pckname="nagios-plugins-linux"

echo "\
Container \"$container\"  status:running  ipaddr:$ipaddr  os:$os
"

if [ "$have_libcurl" = "0" ]; then
   msg "the docker plugin will not be built because libcurl is too old."
else
   msg "the available curl library allows the docker plugin to be built."
fi

msg "testing the build process inside $container ..."
container_exec "\
# install the build prereqs
$pck_install $pcks_dev || exit 1

# create a non-root user for building the software (developer) ...
case $os in
   alpine-*)
      # reuse the group having this gid, if any (e.g. users, gid 100)
      group=
      while IFS=: read -r name _ gid _; do
         [ \"\$gid\" = $usr_gid ] && { group=\$name; break; }
      done < /etc/group
      [ \"\$group\" ] || { addgroup -g $usr_gid developers; group=developers; }
      adduser -D -G \"\$group\" -u $usr_uid -s /bin/sh developer
      addgroup developer abuild
      #abuild-keygen -a -i -n
   ;;
   *) groupadd -g $usr_gid developers
      useradd -m -g $usr_gid -u $usr_uid -s /bin/bash developer
   ;;
esac

# ... and switch to this user
su - developer -c '
msg () { echo \"*** info: \$1\"; }

mkdir -p $targetdir

if [ \"'$pck_format'\" = apk ]; then
   mkdir -p ~/${pckname}
   cp -p $shared_disk_container/${pckname}*.tar.* ~/${pckname}
   cp -p $shared_disk_container/$specfile ~/${pckname}

   msg \"creating the required abuild certificates ...\"
   abuild-keygen -n -a
   cat .abuild/abuild.conf
   echo
   find /home/developer/.abuild/ -name \"*rsa*\" -exec cat {} \\;
   echo
   source .abuild/abuild.conf
   export PACKAGER_PRIVKEY=\"\$PACKAGER_PRIVKEY\"

   msg \"creating the apk packages ...\"
   cd ~/${pckname}
   abuild checksum || exit 1
   abuild || exit 1

   if [ \"'$targetdir'\" ]; then
      msg \"copying the apk packages to the target folder ...\"
      cp -p ../packages/developer/\$(arch)/*.apk $targetdir || exit 1
   fi
elif [ \"'$pck_format'\" = rpm ] && [ \"'$specfile'\" ]; then
   mkdir -p ~/rpmbuild/{BUILD,RPMS,SOURCES,SPECS,SRPMS}
   cp -p $shared_disk_container/$specfile ~/rpmbuild/SPECS/
   cp -p $shared_disk_container/${pckname}*.tar.* ~/rpmbuild/SOURCES/

   msg \"creating the rpm packages ...\"
   pushd ~/rpmbuild/SPECS/ &>/dev/null
   rpmbuild \
      --define=\"dist $pck_dist\" \
      --define=\"_topdir \$HOME/rpmbuild\" \
      --define=\"have_libcurl $have_libcurl\" \
      --define=\"have_libvarlink $have_libvarlink\" \
      -ba ${pckname}.spec || exit 1

   msg \"testing the installation of the rpm packages ...\"
   # the packages built here are not signed, and rpm 6 (Fedora 44+)
   # refuses unsigned packages by default: the digests are still checked
   rpm --test --nosignature -hiv ../RPMS/*/*.rpm || exit 1

   if [ \"'$targetdir'\" ]; then
      msg \"copying the rpm packages to the target folder ...\"
      cp -p ../SRPMS/*.src.rpm ../RPMS/*/*.rpm $targetdir || exit 1
   fi
   popd &>/dev/null
elif [ \"'$pck_format'\" = deb ]; then
   msg \"creating the origin package ${pckname}_${usr_pckver}.orig.tar.xz...\"
   mkdir -p ~/debian-build
   cp $shared_disk_container/${pckname}-${usr_pckver}.tar.xz \
      ~/debian-build/${pckname}_${usr_pckver}.orig.tar.xz

   export PATH=\$PATH:/usr/sbin:/sbin

   msg \"creating the deb package and build files for version ${usr_pckver}...\"
   cd ~/debian-build
   tar xf ${pckname}_${usr_pckver}.orig.tar.xz
   cd ~/debian-build/${pckname}-${usr_pckver}
   debuild -us -uc || exit 1
   msg \"testing the installation of the deb package(s) ...\"
   dpkg --dry-run -i ../*.deb || exit 1

   if [ \"'$targetdir'\" ]; then
      msg \"copying the debian packages to the target folder ...\"
      cp -p ../*.{changes,deb,dsc,orig.tar.*} $targetdir || exit 1
   fi
fi
'"
build_status=$?

[ "$build_status" -eq 0 ] ||
   die "the build failed inside $container (exit status: $build_status)"
msg "the build completed successfully"

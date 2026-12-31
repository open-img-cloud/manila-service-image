#!/usr/bin/env bash
# Stands in for Manila's generic driver, which has no agent: it logs in with the key pair and
# runs commands. Creates an NFS and a CIFS share, and uses them from the runner, as a client does.
# The SSH login itself proves that the image fetched the key from the metadata service: it has no
# other way to get it.
set -euo pipefail

fail() {
  echo "::error::$*"
  guest 'systemctl --failed --no-pager; systemctl status nfs-server smbd --no-pager; sudo journalctl -b --no-pager -n 80' || true
  exit 1
}

guest 'sudo -n true' || fail "no passwordless sudo"
for user in manila root; do
  [[ "$(guest "sudo passwd -S $user" | cut -d' ' -f2)" == L ]] || fail "the password of $user is not locked"
done

deadline=$(( SECONDS + 120 ))
until guest 'systemctl is-active --quiet nfs-server smbd'; do
  (( SECONDS < deadline )) || fail "nfs-server or smbd is not running"
  sleep 3
done

# From here on, the runner is the client of the shares. The instance sees it at 169.254.169.1.
client=169.254.169.1
monitor hostfwd_add net0 tcp:127.0.0.1:20490-:2049
monitor hostfwd_add net0 tcp:127.0.0.1:4450-:445
if ! command -v mount.nfs4 >/dev/null || ! command -v smbclient >/dev/null; then
  { sudo apt-get -q update && sudo apt-get -qy install nfs-common smbclient; } >/dev/null
fi
mnt="$WORK_DIR/mnt"
mkdir -p "$mnt"
trap 'sudo umount -lf "$mnt" 2>/dev/null || true' EXIT
mount_nfs() {
  sudo mount -t nfs4 -o port=20490,soft,timeo=100,retry=0 127.0.0.1:/shares/oic "$mnt"
}
smb() {  # smb <command>: anonymous session, as with access rules by IP address
  smbclient //127.0.0.1/oic -p 4450 -N -c "$1" 2>&1
}

guest 'set -e
  sudo mkdir -p /shares/oic
  sudo chmod 777 /shares/oic
  echo written-by-the-server | sudo tee /shares/oic/file >/dev/null'

# NFS: an access rule for another address first, then for the client.
guest 'sudo exportfs -o rw,no_subtree_check,no_root_squash 192.0.2.1:/shares/oic' || fail "exportfs failed"
if mount_nfs 2>/dev/null; then
  fail "NFS: a client without an access rule can mount the share"
fi
guest "sudo exportfs -o rw,no_subtree_check,no_root_squash $client:/shares/oic
  sudo cp /var/lib/nfs/etab /etc/exports && sudo exportfs -a" || fail "exportfs failed"
mount_nfs || fail "NFS: the client cannot mount the share"
grep -qx written-by-the-server "$mnt/file" || fail "NFS: the client cannot read"
echo written-over-nfs | sudo tee "$mnt/nfs" >/dev/null || fail "NFS: the client cannot write"
sudo umount "$mnt"
guest 'grep -qx written-over-nfs /shares/oic/nfs' || fail "NFS: what the client wrote is lost"
echo "NFS: share mounted, read and written by the client, refused without an access rule"

# CIFS: the same, with the calls of the driver to the Samba registry.
guest 'set -e
  sudo net conf addshare oic /shares/oic writeable=y guest_ok=y
  sudo net conf setparm oic browseable yes
  sudo net conf setparm oic "create mask" 0755
  sudo net conf setparm oic "hosts deny" 0.0.0.0/0
  sudo net conf setparm oic "hosts allow" 127.0.0.1
  sudo net conf setparm oic "read only" no
  sudo smbcontrol all reload-config' || fail "the Samba registry does not take a share"
if out=$(smb ls); then
  fail "CIFS: a client without an access rule can open the share: $out"
fi
guest "sudo net conf setparm oic 'hosts allow' '127.0.0.1 $client' && sudo smbcontrol all reload-config" ||
  fail "the Samba registry does not take an access rule"
out=$(smb "get file $WORK_DIR/file; put $WORK_DIR/file cifs") || fail "CIFS: the client cannot read or write: $out"
grep -qx written-by-the-server "$WORK_DIR/file" || fail "CIFS: the client reads something else: $out"
guest 'grep -qx written-by-the-server /shares/oic/cifs' || fail "CIFS: what the client wrote is lost"
guest 'sudo net conf delshare oic 2>/dev/null' || fail "the share cannot be removed from the Samba registry"
echo "CIFS: share opened, read and written by the client, refused without an access rule"

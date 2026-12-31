#!/usr/bin/env bash
# What Manila's generic driver does on its service instance: log in with the key pair, export a
# directory over NFS, add a CIFS share to the Samba registry. The SSH login itself proves that
# the image fetched the key from the metadata service: it has no other way to get it.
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

guest 'set -e
  sudo mkdir -p /shares/oic /mnt/oic
  echo written-by-the-server | sudo tee /shares/oic/file >/dev/null
  sudo exportfs -o rw,no_subtree_check,no_root_squash 127.0.0.1:/shares/oic
  sudo mount -t nfs 127.0.0.1:/shares/oic /mnt/oic
  grep -qx written-by-the-server /mnt/oic/file
  echo written-by-the-client | sudo tee /mnt/oic/file >/dev/null
  sudo umount /mnt/oic
  grep -qx written-by-the-client /shares/oic/file' || fail "NFS export, mount, read or write failed"
echo "NFS share exported, mounted, read and written"

guest 'set -e
  sudo net conf addshare oic /shares/oic writeable=y guest_ok=y
  sudo net conf setparm oic "hosts allow" 127.0.0.1
  sudo net conf list | grep -qx "\[oic\]"
  sudo net conf delshare oic 2>/dev/null' || fail "the Samba registry does not take a share"
echo "CIFS share added to the Samba registry and removed"

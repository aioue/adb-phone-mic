#!/bin/sh
# Installs the built PhoneMic<N>.driver bundles into the HAL plug-in folder. Run as root (make install
# does, through sudo). Usage: install-drivers.sh <build drivers dir> <HAL dir> <slot count>
#
# A changed driver goes in as a new copy swapped in by rename, never written over in place: the
# kernel keeps the code signature it validated for the old file, so the running driver service
# crashed and the new binary would not load ("CODE SIGNING: rejecting invalid page", "Couldn't
# communicate with a helper application"; 2026-12-07, when a plain copy overwrote it). Only changed
# drivers are copied.
# Drivers for slots above the count are left from a larger setting, so they are removed.
# coreaudiod loads HAL plug-ins only at start; launchd restarts it at once and audio drops for a
# moment. -9: a hung coreaudiod ignores SIGTERM (2026-12-07), and this is the step that installs the
# fix. It is restarted only when something changed.
set -e
src=$1
hal=$2
slots=$3
changed=0
for n in $(seq 1 "$slots"); do
  d=PhoneMic$n.driver
  if ! diff -rq "$src/$d" "$hal/$d" >/dev/null 2>&1; then
    rm -rf "$hal/.$d.new"
    /usr/bin/ditto "$src/$d" "$hal/.$d.new"
    chown -R root:wheel "$hal/.$d.new"
    chmod -R u=rwX,go=rX "$hal/.$d.new"
    rm -rf "$hal/$d"
    mv "$hal/.$d.new" "$hal/$d"
    changed=1
  fi
done
for p in "$hal"/PhoneMic[1-9].driver; do
  [ -d "$p" ] || continue
  n=${p##*PhoneMic}
  n=${n%.driver}
  if [ "$n" -gt "$slots" ]; then
    rm -rf "$p"
    changed=1
  fi
done
if [ "$changed" = 1 ]; then
  killall -9 coreaudiod || true
  echo "drivers installed, coreaudiod restarted"
else
  echo "drivers unchanged"
fi

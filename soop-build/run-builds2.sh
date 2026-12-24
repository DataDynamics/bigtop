#!/bin/bash
# Runs inside the build container as jenkins. Builds each component RPM in order and records real exit codes.
. /etc/profile.d/bigtop.sh
cd /ws/bigtop
for c in "$@"; do
  echo "$(date '+%F %T') START $c" >> /ws/logs/status.txt
  [ -f /ws/logs/$c.log ] && mv /ws/logs/$c.log /ws/logs/$c.log.$(date +%H%M%S)
  ./gradlew $c-clean $c-rpm -PbuildThreads=16 --no-daemon > /ws/logs/$c.log 2>&1
  rc=$?
  echo "$(date '+%F %T') END $c exit=$rc" >> /ws/logs/status.txt
done

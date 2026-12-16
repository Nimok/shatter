"""Log host clock pauses for e2e/load.sh.

    python3 -I e2e/clock_watch.py <output file>

Wakes every 10 ms and appends `<unix time> <pause ms>` to the output file
whenever a wake-up comes more than 50 ms late. A pause that long on an idle
host means the whole machine stopped (a WSL2 or Docker VM being descheduled, a
host sleep), freezing the server and perfdhcp alike: perfdhcp then sends the
packets it owes in one burst, more than the server's socket buffer holds, and
the step loses them without the server being at fault (issue #68).
Runs until killed.
"""
import sys
import time

out = open(sys.argv[1], "a", buffering=1)
prev = time.monotonic()
while True:
    time.sleep(0.01)
    now = time.monotonic()
    late = now - prev - 0.01
    if late > 0.05:
        out.write(f"{time.time():.3f} {late * 1000:.0f}\n")
    prev = now

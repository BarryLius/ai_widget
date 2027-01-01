#!/usr/bin/env python3
"""Sample process trees without logging command arguments. Pass all WebKit root PIDs separately."""
import argparse
import ctypes as c
import json
import time

lib = c.CDLL('/usr/lib/libproc.dylib')
clock = (c.c_uint32 * 2)()
lib.mach_timebase_info(c.byref(clock))
seconds = clock[0] / clock[1] / 1e9


def usage(pid):
    # rusage_info_v1 (sys/resource.h), including terminated children.
    fields = (c.c_uint64 * 18)()
    if lib.proc_pid_rusage(pid, 1, c.byref(fields)):
        return None
    return (sum(fields[i] for i in (2, 3, 12, 13)) * seconds,
            fields[5] + fields[15], fields[9], fields[10])


def descendants(roots):
    pids = set(roots)
    queue = list(roots)
    while queue:
        children = (c.c_int * 1024)()
        n = lib.proc_listchildpids(queue.pop(), children, c.sizeof(children))
        for child in children[:max(0, n)]:
            if child > 0 and child not in pids:
                pids.add(child)
                queue.append(child)
    return pids - set(roots)


def measure(roots, duration, step):
    start = time.monotonic()
    initial = {p: usage(p) for p in roots}
    if not all(initial.values()):
        raise SystemExit("Check PIDs and access")
    peak = 0
    while True:
        elapsed = max(time.monotonic() - start, .001)
        current = {p: usage(p) for p in roots}
        if any(not v or v[3] != initial[p][3] for p, v in current.items()):
            break
        children = [u for p in descendants(roots) if (u := usage(p))]
        footprint = sum(u[2] for u in [*current.values(), *children]) / 1048576
        peak = max(peak, footprint)
        cpu = sum(v[0] - initial[p][0] for p, v in current.items())
        wakes = sum(v[1] - initial[p][1] for p, v in current.items())
        print(json.dumps(dict(seconds=round(elapsed, 2), footprintMiB=round(footprint, 2),
                              peakMiB=round(peak, 2), children=len(children),
                              cpuPercent=round(cpu / elapsed * 100, 3),
                              interruptWakeups=wakes)), flush=True)
        if elapsed >= duration:
            break
        time.sleep(min(step, duration - elapsed))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("roots", nargs="+", type=int)
    parser.add_argument("--seconds", type=int, default=2100)
    parser.add_argument("--step", type=float, default=1)
    args = parser.parse_args()
    measure(args.roots, args.seconds, args.step)

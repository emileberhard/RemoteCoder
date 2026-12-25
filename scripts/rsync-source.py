#!/usr/bin/env python3
"""Give one source-transfer process the descriptor limit its host supports."""

import os
import resource
import subprocess
import sys

from build_support import source_sync_command


MAX_DESCRIPTORS = 65536


def transfer_limit(soft, hard, host_max):
    maximum = min(MAX_DESCRIPTORS, host_max)
    if hard != resource.RLIM_INFINITY:
        maximum = min(maximum, hard)
    return max(soft, maximum)


def process_file_limit():
    if sys.platform != "darwin":
        return MAX_DESCRIPTORS
    return int(
        subprocess.check_output(["sysctl", "-n", "kern.maxfilesperproc"], text=True)
    )


def main():
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    requested = transfer_limit(soft, hard, process_file_limit())
    if requested > soft:
        resource.setrlimit(resource.RLIMIT_NOFILE, (requested, hard))
    arguments = sys.argv[1:]
    if arguments[:1] == ["sync"]:
        command = source_sync_command(arguments[1:])
    else:
        command = ["rsync", *arguments]
    os.execvp(command[0], command)


if __name__ == "__main__":
    main()

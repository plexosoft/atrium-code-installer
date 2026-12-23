#!/usr/bin/env python3
"""Run a command in a new terminal and answer its prompts.

Usage: terminal.py COMMAND PROMPT ANSWER [PROMPT ANSWER]...
Prints everything the terminal showed and returns the command's exit status.
"""
import os
import pty
import select
import sys
import time

command, answers = sys.argv[1], list(zip(sys.argv[2::2], sys.argv[3::2]))
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "-c", command])
output, position, deadline = "", 0, time.time() + 45
while time.time() < deadline:
    if select.select([fd], [], [], 0.2)[0]:
        try:
            data = os.read(fd, 65536)
        except OSError:
            break
        if not data:
            break
        output += data.decode(errors="replace")
    if answers and answers[0][0] in output[position:]:
        position = output.index(answers[0][0], position) + len(answers[0][0])
        time.sleep(0.3)  # Let the prompt switch echo off, as a person typing would.
        os.write(fd, (answers.pop(0)[1] + "\n").encode())
else:
    os.kill(pid, 9)
    print("TIMED OUT")
print(output)
if answers:
    print("UNANSWERED:", answers)
status = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
sys.exit(status if not answers else 99)

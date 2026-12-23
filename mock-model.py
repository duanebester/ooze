#!/usr/bin/env python3
"""A scripted stand-in for the model server, for testing Ooze without a model.

What you ask decides what it does:
  run <command>   proposes that command, then shows the last line of its output
  pin             pins a system monitor that updates every 2 seconds
  pin broken      pins a screen whose command does not print what it uses
  plain           answers in Markdown instead of OpenUI
  bad             proposes a command with broken arguments, then recovers
  slow            says nothing for a minute
  anything else   answers with a sample screen
"""
import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SAMPLE = """root = Stack([title, numbers, card, more])
title = Text("Everything looks fine", "heading")
numbers = Stack([used, free], "row")
used = Metric("Used (MB)", 29)
free = Metric("Free (MB)", 963)
card = Card("Checks", [network, disk])
network = Stack([Tag("OK", "green"), Text("Network")], "row")
disk = Stack([Tag("Low", "red"), Text("Disk space")], "row")
more = Button("Show uptime", @ToAssistant("run uptime"))"""


MONITOR_COMMAND = r"""echo "time=$(date +%T)"
awk '{print "load=" $1}' /proc/loadavg
awk '/^MemTotal/{t=$2} /^MemAvailable/{a=$2} END{printf "used=%d\nfree=%d\n",
  (t-a)/1024, a/1024}' /proc/meminfo
df -m / | awk 'NR==2{print "disk=" $3}'"""

MONITOR_SCREEN = """root = Stack([title, top, card, more])
title = Text("System monitor", "heading")
top = Stack([load, used, free], "row")
load = Metric("Load", data.load)
used = Metric("Used (MB)", data.used)
free = Metric("Free (MB)", data.free)
card = Card("Disk", [disk, Text("Checked at " + data.time)])
disk = Metric("Used (MB)", data.disk)
more = Button("Show uptime", @ToAssistant("run uptime"))"""


def answer(messages):
    """Returns the text and the tool arguments; one of them is None."""
    last = messages[-1]
    asked = next(m["content"] for m in reversed(messages) if m["role"] == "user")
    if last["role"] == "tool" and "arguments must be JSON" not in last["content"]:
        line = json.dumps(last["content"].splitlines()[-1])
        output = json.dumps(last["content"][-400:])
        return f'root = Stack([Text({line}, "heading"), Card("Output", [Text({output})])])', None
    if asked.startswith("run "):
        return None, json.dumps({"reason": "You asked for it.", "command": asked[4:]})
    if asked.startswith("pin"):
        command = "echo load=1" if asked == "pin broken" else MONITOR_COMMAND
        return None, json.dumps({"reason": "You asked for a monitor.", "command": command,
                                 "seconds": 2, "screen": MONITOR_SCREEN})
    if asked == "bad":
        fixed = json.dumps({"reason": "Second try.", "command": "echo recovered"})
        return None, fixed if last["role"] == "tool" else '{"command": "echo'
    if asked == "plain":
        return "**Hello** from a model that ignored its instructions.", None
    if asked == "slow":
        time.sleep(60)
    return SAMPLE, None


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        text, arguments = answer(request["messages"])
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        if arguments is not None:
            call = {"index": 0, "id": f"call_{len(request['messages'])}", "type": "function"}
            name = "pin_screen" if "screen" in arguments else "run_command"
            call["function"] = {"name": name, "arguments": ""}
            self.event({"tool_calls": [call]})
        for start in range(0, len(text or arguments), 12):
            chunk = (text or arguments)[start:start + 12]
            if text is not None:
                self.event({"content": chunk})
            else:
                self.event({"tool_calls": [{"index": 0, "function": {"arguments": chunk}}]})
            time.sleep(0.02)
        self.wfile.write(b"data: [DONE]\n\n")

    def event(self, delta):
        data = json.dumps({"choices": [{"index": 0, "delta": delta}]})
        self.wfile.write(f"data: {data}\n\n".encode())
        self.wfile.flush()


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8001
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()

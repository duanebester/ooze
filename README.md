# Ooze

A tiny Linux distro that boots straight into an AI agent. It has no desktop and no browser. You
ask for something, the agent proposes a shell command, and nothing runs until you approve it. The
model designs each answer's interface, and Ooze draws it with native controls.

![A slime containment dashboard that Qwen4 generated in Ooze](docs/screenshot.png)

*Qwen4 generated this screen from the prompt at the top. The lab and its data are made up.*

## Pinned screens

Ask for something that should stay, such as "pin a system monitor". The agent proposes a command and
a screen for its values. You approve once, and Ooze repeats that exact command and updates the
screen, without asking the model again. It is still there after a restart, until you unpin it. One
screen can be pinned at a time.

## What it is made of

- **Linux 6.18.7**, the standard kernel with a small config of our own.
- **BusyBox, glibc and fonts**, assembled into an image by [Buildroot](https://buildroot.org).
- **`ooze-shell`**, written in Zig with [Gooey](https://github.com/duanebester/gooey). It draws
  the whole screen, including the approval panel, which the model cannot draw over or press.
- **`oozed`**, written in Zig. It asks the model, saves the conversation, updates the pinned
  screen, and runs approved commands as `agent`, a user without root access.

The kernel is about 10 MB and the files on disk are about 11 MB. **The model is not included.** It
runs on another machine, or on the computer that hosts the virtual machine.

## Status

Ooze is an early experiment. It runs only in QEMU, as a 64-bit ARM virtual machine, and does not
support real hardware yet. It works with OpenAI-compatible model servers over plain HTTP without
an API key, so hosted services such as OpenAI do not work yet.

## Run it

You need Docker to build the image and QEMU to boot it. On a Mac, `brew install qemu` provides
QEMU.

```sh
./build.sh          # Writes out/Image and out/rootfs.ext4. The first build is slow.
./mock-model.py     # A scripted stand-in for a model. Leave it running.
./run.sh            # Run this in another terminal. It opens Ooze in a window.
```

The mock gives fixed answers: `run uptime` proposes that command, `pin` pins a system monitor, and
most other messages show a sample screen. For real answers, use a model server instead:

- `./model.sh` serves Qwen4 35B on port 8001. It expects Unsloth's `llama-server` and the model to
  be downloaded already, and it needs about 60 GB of memory.
- `MODEL_URL=http://host:port/v1 ./run.sh` uses any other compatible server.

On a Mac, the window is drawn at twice the resolution for Retina screens. If it is too big, use
`SCALE=1 ./run.sh`. Your conversation and pinned screen are kept between runs, but `./build.sh`
erases them.

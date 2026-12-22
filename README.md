# ooze

A small Linux image that boots straight into an AI agent. The screen is a native
[Gooey](https://github.com/duanebester/gooey) app, and the agent runs shell commands only after
you approve them.

- `ooze-shell` draws the screen, including the model's answers and the approval panel.
- `oozed` asks the model, saves the conversation and runs approved commands as the unprivileged
  `agent` user.
- Buildroot supplies the rest: Linux, BusyBox, glibc and fonts.

It runs in QEMU on ARM64. It does not support real hardware yet.

## Run it

You need Docker to build and `qemu-system-aarch64` to boot.

```sh
./build.sh          # Writes out/Image and out/rootfs.ext4. The first build is slow.
./mock-model.py     # A scripted model for testing. Leave it running.
./run.sh            # In another terminal.
```

`./model.sh` serves a real local model instead of the mock. To use another OpenAI-compatible
server, set `MODEL_URL` when you run `./run.sh`. The server must accept plain HTTP without an API
key.

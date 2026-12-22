FROM debian:12
RUN apt-get update && apt-get install -y --no-install-recommends \
    bc bison build-essential ca-certificates cmake cpio curl file flex git libssl-dev \
    ninja-build patch perl python3 rsync unzip wget xz-utils \
    && rm -rf /var/lib/apt/lists/*

RUN curl -fsSLo /tmp/buildroot.tar.xz https://buildroot.org/downloads/buildroot-2026.11.tar.xz \
    && echo "55ca95e9c864403ebd87e346110a68d8c079644e9922cd886872674e4797d616  /tmp/buildroot.tar.xz" | sha256sum -c \
    && mkdir /opt/buildroot \
    && tar -C /opt/buildroot --strip-components=1 -xf /tmp/buildroot.tar.xz \
    && rm /tmp/buildroot.tar.xz

RUN arch=$(uname -m) \
    && case "$arch" in \
        aarch64) sum=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795 ;; \
        x86_64) sum=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a ;; \
    esac \
    && curl -fsSLo /tmp/zig.tar.xz "https://ziglang.org/download/0.17.1/zig-$arch-linux-0.17.1.tar.xz" \
    && echo "$sum  /tmp/zig.tar.xz" | sha256sum -c \
    && mkdir /opt/zig \
    && tar -C /opt/zig --strip-components=1 -xf /tmp/zig.tar.xz \
    && ln -s /opt/zig/zig /usr/local/bin/zig \
    && rm /tmp/zig.tar.xz

# The container builds as root, which some configure scripts refuse by default.
ENV FORCE_UNSAFE_CONFIGURE=1
ENV BR2_DL_DIR=/build/dl
WORKDIR /opt/buildroot

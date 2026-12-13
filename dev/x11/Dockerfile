# Development desktop, not a runtime dependency of Quiver.
FROM debian:trixie-slim
ARG EMACS_VERSION=30.1
ARG EMACS_BUILD_JOBS=4
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl xz-utils git make gcc g++ pkg-config \
    emacs-gtk fonts-dejavu-core \
    xvfb xauth x11-utils x11vnc novnc websockify openbox picom xdotool scrot \
    libgl1-mesa-dri libglx-mesa0 \
    rsync python3 python3-pil python3-xlib python3-cairo file \
    libcairo2-dev libxcb1-dev libxcb-shape0-dev libxcb-damage0-dev libxcb-xfixes0-dev libx11-dev libxrender-dev libxext-dev libxfixes-dev \
    libxcomposite-dev libxdamage-dev libxi-dev libxrandr-dev libgtk-3-dev \
    && rm -rf /var/lib/apt/lists/*

# Debian 13 provides 30.1. Opt into the official 31.1 release with
# QUIVER_EMACS_VERSION=31.1. The source digest is from FreeBSD ports'
# editors/emacs distinfo for the 31.1 release.
RUN if [ "$EMACS_VERSION" = 31.1 ]; then \
      apt-get update && apt-get install -y --no-install-recommends \
        texinfo libncurses-dev libgnutls28-dev libjansson-dev \
        libjpeg-dev libpng-dev libgif-dev libtiff-dev libxpm-dev \
        librsvg2-dev libxml2-dev libharfbuzz-dev libsqlite3-dev liblcms2-dev \
      && rm -rf /var/lib/apt/lists/* \
      && curl --fail --show-error --silent --location --retry 3 \
        https://ftp.gnu.org/gnu/emacs/emacs-31.1.tar.xz -o /tmp/emacs.tar.xz \
      && echo '1da5790d9580c81932b5bf700633114468da7b3412d69faa767daebf974f4586  /tmp/emacs.tar.xz' | sha256sum -c - \
      && tar -xf /tmp/emacs.tar.xz -C /tmp \
      && cd /tmp/emacs-31.1 \
      && ./configure --prefix=/usr/local --with-x --with-x-toolkit=gtk3 \
        --with-cairo --with-modules --without-native-compilation \
        --without-tree-sitter --without-sound --without-dbus --without-gsettings \
        --without-gpm --without-mailutils \
      && make -j"$EMACS_BUILD_JOBS" && make install \
      && cd / && rm -rf /tmp/emacs-31.1 /tmp/emacs.tar.xz; \
    elif [ "$EMACS_VERSION" != 30.1 ]; then \
      echo "EMACS_VERSION must be 30.1 or 31.1" >&2; exit 1; \
    fi
RUN emacs -Q --batch --eval "(unless (and (string-prefix-p \"$EMACS_VERSION\" emacs-version) (fboundp 'module-load)) (error \"Unexpected Emacs version or missing module support\"))" \
    && useradd -m -s /bin/bash quiver \
    && mkdir -p /work/quiver && chown -R quiver:quiver /work
COPY dev/x11/start.sh /usr/local/bin/quiver-lab
RUN chmod 755 /usr/local/bin/quiver-lab
USER quiver
WORKDIR /work/quiver
ENV DISPLAY=:99 GDK_BACKEND=x11
ENTRYPOINT ["/usr/local/bin/quiver-lab"]
CMD ["desktop"]

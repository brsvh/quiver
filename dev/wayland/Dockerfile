# A real Wayland client nested inside a capturable X11 desktop.
FROM debian:trixie-slim AS lab-base
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates git make gcc pkg-config file rsync \
    emacs-pgtk libgtk-3-dev libcairo2-dev \
    weston wayland-utils dbus-daemon fonts-dejavu-core xkb-data \
    xvfb openbox x11-utils x11vnc novnc websockify xdotool scrot \
    python3 python3-cairo python3-pil python3-xlib \
    && rm -rf /var/lib/apt/lists/*
RUN emacs -Q --batch --eval "(unless (and (string-prefix-p \"30.1\" emacs-version) (fboundp 'module-load)) (error \"Expected Emacs 30.1 with dynamic modules\"))" \
    && useradd -m -s /bin/bash quiver \
    && mkdir -p /work/quiver && chown -R quiver:quiver /work
COPY dev/wayland/start.sh /usr/local/bin/quiver-wayland-lab
RUN chmod 755 /usr/local/bin/quiver-wayland-lab
USER quiver
WORKDIR /work/quiver
ENTRYPOINT ["/usr/local/bin/quiver-wayland-lab"]
CMD ["desktop"]

# Keep Weston and the GTK stack fixed across Emacs versions. Build the
# official 31.1 release with PGTK, not the headless CI binary.
FROM lab-base AS lab31
USER root
RUN apt-get update && apt-get install -y --no-install-recommends \
    curl xz-utils texinfo libncurses-dev libgnutls28-dev libjpeg-dev \
    libgif-dev libtiff-dev libxpm-dev librsvg2-dev libwebp-dev libpng-dev \
    libxml2-dev libharfbuzz-dev libdbus-1-dev libacl1-dev libselinux1-dev \
    && rm -rf /var/lib/apt/lists/*
# SHA256 from the GNU Emacs 31.1 release announcement, 2026-08-24.
RUN cd /tmp \
    && curl -fL --retry 3 -o emacs-31.1.tar.xz https://ftp.gnu.org/gnu/emacs/emacs-31.1.tar.xz \
    && echo '1da5790d9580c81932b5bf700633114468da7b3412d69faa767daebf974f4586  emacs-31.1.tar.xz' | sha256sum -c - \
    && tar -xf emacs-31.1.tar.xz \
    && cd emacs-31.1 \
    && ./configure --prefix=/opt/emacs-31.1 --with-pgtk --with-modules \
       --without-native-compilation --without-tree-sitter --without-gpm \
    && make -j"$(nproc)" \
    && make install \
    && test -r /opt/emacs-31.1/include/emacs-module.h \
    && rm -rf /tmp/emacs-31.1 /tmp/emacs-31.1.tar.xz
ENV PATH=/opt/emacs-31.1/bin:$PATH EMACS_INCLUDE=/opt/emacs-31.1/include
USER quiver
RUN emacs -Q --batch --eval '(unless (and (equal emacs-version "31.1") (member "PGTK" (split-string system-configuration-features)) (fboundp (quote module-load))) (error "Expected Emacs 31.1 PGTK with dynamic modules"))'

# Additional real compositor implementations using the same Emacs/GTK build.
# Only the selected Docker target installs its compositor dependencies.
FROM lab-base AS lab-mutter
USER root
RUN apt-get update && apt-get install -y --no-install-recommends \
    mutter libgl1-mesa-dri libegl-mesa0 libglx-mesa0 \
    && rm -rf /var/lib/apt/lists/*
ENV QUIVER_WAYLAND_COMPOSITOR=mutter
USER quiver

FROM lab-base AS lab-kwin
USER root
# Debian gives kwin_wayland CAP_SYS_NICE=ep for desktop sessions.
# Remove that unnecessary file capability for the unprivileged nested lab.
RUN apt-get update && apt-get install -y --no-install-recommends \
    kwin-wayland breeze-cursor-theme libgl1-mesa-dri libegl-mesa0 libcap2-bin \
    && setcap -r /usr/bin/kwin_wayland \
    && test -z "$(getcap /usr/bin/kwin_wayland)" \
    && rm -rf /var/lib/apt/lists/*
ENV QUIVER_WAYLAND_COMPOSITOR=kwin
USER quiver

# The unqualified Docker/Compose build remains the fast Debian 30.1 lab.
FROM lab-base AS lab30

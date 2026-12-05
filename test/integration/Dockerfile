# Two stand-ins used only by the integration test, built with --target.
#
# "server" is a fresh Ubuntu 24.04 server: systemd as PID 1, sshd running, and
# a cloud-init style drop-in that allows root and password logins, the way
# provider images often ship.
#
# "home" is the owner's own machine: the same system plus age, which the
# backup scripts under home/ need. The server stage does not get age here, so
# the test still proves that bootstrap installs it.
FROM ubuntu:24.04 AS server
ENV DEBIAN_FRONTEND=noninteractive container=docker
RUN apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends \
      systemd systemd-sysv dbus openssh-server sudo ca-certificates curl \
      iproute2 iputils-ping kmod procps wireguard-go wireguard-tools \
      nmap dnsutils netcat-openbsd \
 && rm -rf /var/lib/apt/lists/* \
 && printf 'PasswordAuthentication yes\nPermitRootLogin yes\n' > /etc/ssh/sshd_config.d/50-cloud-init.conf \
 && systemctl mask systemd-udevd.service systemd-udev-trigger.service systemd-modules-load.service \
      systemd-networkd-wait-online.service getty@tty1.service console-getty.service
STOPSIGNAL SIGRTMIN+3
VOLUME ["/var/lib/docker"]
CMD ["/sbin/init"]

FROM server AS home
RUN apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends age \
 && rm -rf /var/lib/apt/lists/*

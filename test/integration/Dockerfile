# A stand-in for a fresh Ubuntu 24.04 server, used only by the integration
# test: systemd as PID 1, sshd running, and a cloud-init style drop-in that
# allows root and password logins, the way provider images often ship.
FROM ubuntu:24.04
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

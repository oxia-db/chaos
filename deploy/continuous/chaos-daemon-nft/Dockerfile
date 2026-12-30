# Chaos Mesh's daemon with iptables on the nf_tables backend: the kind `dp` VM kernel (6.18) has no legacy
# iptables filter table (CONFIG_IP_NF_FILTER unset), so with the image's default (legacy) every NetworkChaos
# failed with "can't initialize iptables table `filter'" and was never injected.
FROM ghcr.io/chaos-mesh/chaos-daemon:v2.8.4
RUN update-alternatives --set iptables /usr/sbin/iptables-nft && update-alternatives --set ip6tables /usr/sbin/ip6tables-nft && iptables --version
